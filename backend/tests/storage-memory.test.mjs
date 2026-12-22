import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
import {EXAMPLE,isCurrentAnswer} from '../core.js';
import {memoryEvidenceIsCurrent,selectMemoryEvidence} from '../memory-core.js';
import {memoryDeletionIds,researchSnapshot,researchToMemory} from '../research-core.js';

// Exercise actual storage callbacks against serialized, rollback-capable
// transactions. Reads observe the previous committed write, never a UI snapshot.
class MemoryDatabase{
  constructor(records={},options={}){
    this.stores=new Map(['memories','sessions','clips','chunks'].map(name=>[name,new Map((records[name]||[]).map(record=>[record.id,structuredClone(record)]))]));
    this.autoCommit=options.autoCommit!==false;this.failPut=options.failPut;this.queue=[];this.active=null;
  }
  transaction(names,mode){
    const db=this,tx={names:Array.from(names),mode,state:'queued',operations:[],error:null};
    const enqueue=execute=>{
      const request={};tx.operations.push(()=>{request.result=execute(request);request.onsuccess?.();});
      if(tx.state==='ready')tx.state='active';
      queueMicrotask(()=>db.pump());return request;
    };
    tx.objectStore=name=>{
      assert.ok(tx.names.includes(name));
      const records=()=>tx.view.get(name);
      const cursorRequest=filter=>{
        let entries,index=0;
        const next=request=>{
          entries??=[...records().values()].filter(filter).map(record=>record.id);
          while(index<entries.length&&!records().has(entries[index]))index++;
          if(index>=entries.length)return null;
          const id=entries[index++];
          return {value:structuredClone(records().get(id)),
            delete(){return enqueue(()=>records().delete(id));},
            continue(){tx.operations.push(()=>{request.result=next(request);request.onsuccess?.();});}};
        };
        return enqueue(next);
      };
      return {
        getAll(){return enqueue(()=>structuredClone([...records().values()]));},
        get(id){return enqueue(()=>structuredClone(records().get(id)));},
        put(record){
          if(db.failPut)throw new DOMException('Storage quota exceeded.','QuotaExceededError');
          const copy=structuredClone(record);return enqueue(()=>{records().set(copy.id,copy);return copy.id;});
        },
        delete(id){return enqueue(()=>records().delete(id));},
        openCursor(){return cursorRequest(()=>true);},
        index(key){return {openCursor(value){return cursorRequest(record=>record[key]===value);}};}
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
    if(!this.active){
      const tx=this.queue.shift();if(!tx)return;
      if(tx.state==='aborted'){this.pump();return;}
      this.active=tx;tx.state='active';tx.view=new Map(tx.names.map(name=>[name,structuredClone(this.stores.get(name))]));
    }
    const tx=this.active;
    if(tx.state!=='active')return;
    const operation=tx.operations.shift();
    if(operation){
      try{operation();}catch(error){tx.error=error;tx.abort();return;}
      queueMicrotask(()=>this.pump());
    }else{tx.state='ready';if(this.autoCommit)this.commit();}
  }
  commit(){
    const tx=this.active;assert.equal(tx.state,'ready');
    if(tx.mode==='readwrite')for(const [name,records] of tx.view)this.stores.set(name,records);
    tx.state='committed';this.active=null;
    queueMicrotask(()=>{tx.oncomplete?.();this.pump();});
  }
  records(name='memories'){return this.stores.get(name);}
}
function storageWith(database){
  const source=readFileSync(new URL('../storage.js',import.meta.url),'utf8').replace(/^import .*$/gm,'').replace(/^export /gm,'');
  const context=vm.createContext({structuredClone,DOMException,EXAMPLE,isCurrentAnswer,memoryEvidenceIsCurrent,memoryDeletionIds,
    IDBKeyRange:{only:value=>value},testDatabase:database});
  vm.runInContext(source+'\ndatabase=testDatabase;',context);
  return vm.runInContext('({saveMemoryResult,deleteMemory,deleteSession,put})',context);
}
const source={id:'source',title:'Budget',text:'50 pounds',memoryVersion:1};
const result=(memories=[source],extra={})=>({id:'answer',title:'Budget answer',text:'Use 50 pounds.',
  memoryEvidence:selectMemoryEvidence(memories,'budget'),relatedMemoryIds:['source'],...extra});
const tick=()=>new Promise(resolve=>setImmediate(resolve));

test('result saving uses a detached input and resolves only after its transaction commits',async()=>{
  const database=new MemoryDatabase({memories:[source]},{autoCommit:false}),storage=storageWith(database);
  const record=result();let settled=false;
  const saving=storage.saveMemoryResult(record).then(value=>{settled=true;return value;});
  record.text='Mutated after save started';record.memoryEvidence[0].text='Mutated snapshot';
  await tick();assert.equal(settled,false);assert.equal(database.records().has('answer'),false);
  database.commit();const saved=await saving;
  assert.equal(saved.text,'Use 50 pounds.');assert.equal(saved.memoryEvidence[0].text,'50 pounds');
  assert.deepEqual(database.records().get('answer'),saved);
});

test('atomic saves reject changed, disabled, deleted, superseded and malformed sources',async()=>{
  const cases=[[],[{...source,text:'75 pounds'}],[{...source,enabled:false}],
    [source,{id:'correction',title:'Budget correction',text:'75 pounds',memoryType:'correction',replacesId:'source'}]];
  for(const memories of cases){
    const database=new MemoryDatabase({memories}),storage=storageWith(database);
    await assert.rejects(storage.saveMemoryResult(result()),/saved information changed/);
    assert.equal(database.records().has('answer'),false);
  }
  const database=new MemoryDatabase({memories:[source]}),storage=storageWith(database);
  await assert.rejects(storage.saveMemoryResult(result([source],{memoryEvidence:null})),/invalid/);
  await assert.rejects(storage.saveMemoryResult(result([source],{evidence:{memories:[{id:'missing',title:'Missing',text:'Gone'}]}})),/saved information changed/);
});

test('source edit queued before save is observed inside the save transaction',async()=>{
  const database=new MemoryDatabase({memories:[source]}),storage=storageWith(database);
  const editing=storage.put('memories',{...source,text:'75 pounds',memoryVersion:2});
  const rejected=assert.rejects(storage.saveMemoryResult(result()),/saved information changed/);
  await Promise.all([editing,rejected]);
  assert.equal(database.records().get('source').text,'75 pounds');assert.equal(database.records().has('answer'),false);
});
test('an edited or paused saved parent prevents saving a child follow-up with no other memory',async()=>{
  const parent={id:'parent',kind:'research',title:'Original question',text:'Original answer'};
  const child=researchSnapshot('Explain why',{id:'unused',revision:0},[parent],{followup:{question:parent.title,answer:parent.text,savedMemoryId:parent.id}});
  const saved=researchToMemory({...child,state:'complete',answer:'Child answer'});
  for(const changed of [{...parent,text:'Edited answer'},{...parent,enabled:false}]){
    const database=new MemoryDatabase({memories:[changed]}),storage=storageWith(database);
    await assert.rejects(storage.saveMemoryResult(saved),/saved information changed/);
    assert.equal(database.records().has(saved.id),false);
  }
});

test('save/delete ordering never resurrects a deleted source or its derived result',async()=>{
  for(const saveFirst of [true,false]){
    const database=new MemoryDatabase({memories:[source]}),storage=storageWith(database);
    if(saveFirst){await Promise.all([storage.saveMemoryResult(result()),storage.deleteMemory('source')]);}
    else{await Promise.all([storage.deleteMemory('source'),assert.rejects(storage.saveMemoryResult(result()),/saved information changed/)]);}
    assert.equal(database.records().size,0);
  }
});

test('save propagates quota and transaction abort errors without confirming a result',async()=>{
  const database=new MemoryDatabase({memories:[source]},{failPut:true}),storage=storageWith(database);
  await assert.rejects(storage.saveMemoryResult(result()),{name:'QuotaExceededError'});
  assert.equal(database.records().has('answer'),false);
  const pendingDB=new MemoryDatabase({memories:[source]},{autoCommit:false}),pendingStorage=storageWith(pendingDB);
  const rejected=assert.rejects(pendingStorage.saveMemoryResult(result()),/interrupted/);
  await tick();pendingDB.active.abort();await rejected;
  assert.equal(pendingDB.records().has('answer'),false);
});

test('meeting saves reject deleted or edited sources while newer live speech preserves captured evidence',async()=>{
  const meeting={id:'meeting',revision:4,contextEpoch:2};
  const database=new MemoryDatabase({sessions:[meeting]}),storage=storageWith(database);
  const record={id:'answer',title:'Answer',text:'Original speech',sessionId:'meeting',revision:3,contextEpoch:2,memoryEvidence:[]};
  await storage.saveMemoryResult(record);
  await assert.rejects(storage.saveMemoryResult({...record,id:'strict-research',kind:'research'}),/meeting context changed/);
  await assert.rejects(storage.saveMemoryResult({...record,id:'edited',contextEpoch:1}),/meeting context changed/);
  await assert.rejects(storage.saveMemoryResult({...record,id:'unknown',sessionId:'missing'}),/no longer exists/);
  await storage.saveMemoryResult({...record,id:'example',sessionId:EXAMPLE.id,revision:EXAMPLE.revision,contextEpoch:undefined});
  await assert.rejects(storage.saveMemoryResult({...record,id:'fake-example',sessionId:EXAMPLE.id+'-other'}),/no longer exists/);
  await storage.saveMemoryResult({id:'standalone',title:'Independent correction',text:'75',memoryType:'correction',replacesId:'missing',memoryEvidence:[]});
});

test('inherited meeting context is checked atomically even without a directly selected meeting',async()=>{
  const database=new MemoryDatabase({sessions:[{id:'meeting',revision:3,contextEpoch:2}]}),storage=storageWith(database);
  const record={id:'child',title:'Follow-up',text:'Earlier context',parentContextEvidence:[{sessionId:'meeting',revision:2,contextEpoch:2}]};
  await storage.saveMemoryResult(record);
  await assert.rejects(storage.saveMemoryResult({...record,id:'stale',parentContextEvidence:[{sessionId:'meeting',revision:1}]}),/follow-up changed/);
  await assert.rejects(storage.saveMemoryResult({...record,id:'deleted',parentContextEvidence:[{sessionId:'missing',revision:1}]}),/no longer exists/);
});

test('meeting deletion removes transitive copied notes and audio but retains independent corrections',async()=>{
  const correction={id:'correction',memoryType:'correction',replacesId:'source',title:'Budget correction',text:'75 pounds'};
  const memories=[{...source,sessionId:'meeting'},correction,
    {id:'derived',evidence:{memories:[{id:'source'}]}},
    {id:'child',relatedMemoryIds:['derived']},
    {id:'correction-answer',memoryEvidence:[{id:'correction',relatedMemoryIds:['source']}]},
    {id:'inherited',parentContextEvidence:[{sessionId:'meeting',revision:1}]},
    {id:'keep',text:'Independent'}];
  const database=new MemoryDatabase({sessions:[{id:'meeting'}],memories,clips:[{id:'clip',sessionId:'meeting'},{id:'keep-clip',sessionId:'other'}],chunks:[{id:1,clipId:'clip'},{id:2,clipId:'keep-clip'}]}),storage=storageWith(database);
  const removed=await storage.deleteSession('meeting');
  assert.deepEqual(Array.from(removed).sort(),['source','derived','child','correction-answer','inherited'].sort());
  assert.deepEqual([...database.records().keys()],['correction','keep']);
  assert.equal(database.records('sessions').size,0);
  assert.deepEqual([...database.records('clips').keys()],['keep-clip']);
  assert.deepEqual([...database.records('chunks').keys()],[2]);
});

test('meeting deletion races with saves safely in either transaction order',async()=>{
  for(const saveFirst of [true,false]){
    const database=new MemoryDatabase({sessions:[{id:'meeting',revision:1}],memories:[{...source,sessionId:'meeting'}]}),storage=storageWith(database);
    const record=result([{...source,sessionId:'meeting'}]);
    if(saveFirst)await Promise.all([storage.saveMemoryResult(record),storage.deleteSession('meeting')]);
    else await Promise.all([storage.deleteSession('meeting'),assert.rejects(storage.saveMemoryResult(record),/saved information changed/)]);
    assert.equal(database.records().size,0);assert.equal(database.records('sessions').size,0);
  }
});
