import {memoryDeletionIds} from './research-core.js';
import {appendLiveContext} from './live-context.js';
import {memoryEvidenceIsCurrent,memoryState} from './memory-core.js';
import {EXAMPLE,isCurrentAnswer} from './core.js';
import {setBriefActionStatus,setBriefQuestionStatus,editReviewedBriefItem} from './meeting-brief-core.js';
import {briefOriginIsCurrent,linkBriefResearch,pruneBriefResearchLinks} from './brief-research-core.js';
import {nextStepIsCurrent} from './next-steps-core.js';
const DB_NAME='aster-personal-assistant-v1';
let database;
export async function openStorage() {
  if(database) return database;
  database=await new Promise((resolve,reject)=>{
    const request=indexedDB.open(DB_NAME,1);
    request.onupgradeneeded=()=>{
      const db=request.result;
      for(const name of ['sessions','clips','memories','settings']) db.createObjectStore(name,{keyPath:'id'});
      const chunks=db.createObjectStore('chunks',{keyPath:'id',autoIncrement:true});
      chunks.createIndex('clipId','clipId');
    };
    request.onsuccess=()=>resolve(request.result);
    request.onerror=()=>reject(request.error);
    request.onblocked=()=>reject(new Error('Close other Aster tabs and reload to open local storage.'));
  });
  database.onversionchange=()=>{database.close(); database=null;};
  return database;
}
async function transaction(stores,mode,run) {
  const db=await openStorage();
  return new Promise((resolve,reject)=>{
    const tx=db.transaction(stores,mode); let result,mutationError;
    tx.oncomplete=()=>resolve(typeof result==='function'?result():result);
    tx.onerror=()=>reject(mutationError||tx.error||new Error('Could not save to this browser.'));
    tx.onabort=()=>reject(mutationError||tx.error||new Error('Local storage was interrupted.'));
    const fail=error=>{mutationError=error;tx.abort();};
    try { result=run(tx,fail); } catch(error) { fail(error); }
  });
}
export async function all(store) { return transaction([store],'readonly',tx=>{const r=tx.objectStore(store).getAll(); return ()=>r.result;}); }
export async function put(store,value) { return transaction([store],'readwrite',tx=>tx.objectStore(store).put(value)); }
export async function remove(store,id) { return transaction([store],'readwrite',tx=>tx.objectStore(store).delete(id)); }
const stringIds=values=>Array.isArray(values)?values.filter(value=>typeof value==='string'&&value):[];
function resultEvidence(record){
  const result=[];
  for(const evidence of [record.memoryEvidence,record.evidence?.memories]){
    if(evidence===undefined)continue;
    if(!Array.isArray(evidence))throw new Error('The saved information is invalid. Ask again before saving.');
    result.push(...evidence);
  }
  return result;
}
function sourceSessionIds(record){
  const values=[record.sessionId,...stringIds(record.relatedSessionIds),record.evidence?.sessionId,...stringIds(record.evidence?.relatedSessionIds),record.briefOrigin?.sessionId,record.evidence?.briefOrigin?.sessionId];
  if(Array.isArray(record.parentContextEvidence))for(const snapshot of record.parentContextEvidence)values.push(snapshot?.sessionId);
  for(const evidence of [record.memoryEvidence,record.evidence?.memories]){
    if(Array.isArray(evidence))for(const snapshot of evidence)values.push(snapshot?.sessionId,...stringIds(snapshot?.relatedSessionIds));
  }
  return [...new Set(stringIds(values))];
}
function sameValue(left,right){
  const canonical=value=>JSON.stringify(value,(_key,item)=>item&&typeof item==='object'&&!Array.isArray(item)?Object.fromEntries(Object.keys(item).sort().map(key=>[key,item[key]])):item);
  return canonical(left)===canonical(right);
}
function linkedOrigin(record){
  const top=record.briefOrigin,nested=record.evidence?.briefOrigin;
  if(top!==undefined&&nested!==undefined&&!sameValue(top,nested))throw new Error('The research question origins do not match.');
  return top===undefined?nested:top;
}
function validateResultSources(saved,memories,sessions){
  const evidence=resultEvidence(saved),origin=linkedOrigin(saved);
  if(!memoryEvidenceIsCurrent(evidence,memories))throw new Error('The saved information changed. Ask again before saving.');
  if(origin!==undefined){
    if(!briefOriginIsCurrent(origin,memories))throw new Error('The reviewed question changed or no longer exists. Research it again before saving.');
    if(!stringIds(saved.relatedMemoryIds).includes(origin.memoryId)||!stringIds(saved.relatedSessionIds).includes(origin.sessionId))throw new Error('The research is missing its reviewed question source links.');
    if(evidence.some(snapshot=>{
      if(snapshot.id===origin.memoryId)return true;
      if(!stringIds(snapshot.relatedMemoryIds).includes(origin.memoryId)&&!stringIds(snapshot.dependencyIds).includes(origin.memoryId))return false;
      const source=memories.find(memory=>memory.id===snapshot.id);
      return source?.kind!=='research'||!sameValue(linkedOrigin(source),origin);
    }))throw new Error('Research this question without also including its source brief as saved memory.');
    for(const id of stringIds(saved.relatedMemoryIds))if(id===saved.id||!memories.some(memory=>memory.id===id))throw new Error('A research source no longer exists. Research the question again.');
  }
  const currentSessions=new Map(sessions.map(session=>[session.id,session]));
  for(const id of sourceSessionIds(saved))if(id!==EXAMPLE.id&&!currentSessions.has(id))throw new Error('A source meeting no longer exists. Ask again before saving.');
  const direct=saved.sessionId?saved:saved.evidence;
  // A reviewed question uses its captured quote, even when meeting notes later
  // change. Additional meeting context still uses the normal freshness checks.
  if(direct?.sessionId&&direct.sessionId!==origin?.sessionId){
    const session=direct.sessionId===EXAMPLE.id?EXAMPLE:currentSessions.get(direct.sessionId);
    const current=Number.isSafeInteger(direct.revision)&&direct.revision>=0&&(saved.kind==='research'?session?.revision===direct.revision:isCurrentAnswer(direct,session));
    if(!current)throw new Error('The meeting context changed. Ask again before saving.');
  }
  for(const source of saved.parentContextEvidence||[]){
    if(!isCurrentAnswer(source,source?.sessionId===EXAMPLE.id?EXAMPLE:currentSessions.get(source?.sessionId)))throw new Error('The meeting context behind this follow-up changed. Start fresh research.');
  }
}
function clonedResult(record){
  const saved=structuredClone(record);
  if(!saved||typeof saved.id!=='string'||!saved.id)throw new Error('The saved result needs an identity.');
  if(saved.parentContextEvidence!==undefined&&!Array.isArray(saved.parentContextEvidence))throw new Error('The saved meeting context is invalid.');
  resultEvidence(saved);return saved;
}
async function memoryAndSessionTransaction(update,{withUndo=false}={}){
  const db=await openStorage();
  return new Promise((resolve,reject)=>{
    const tx=db.transaction(withUndo?['memories','sessions','settings']:['memories','sessions'],'readwrite'),store=tx.objectStore('memories');
    let result,mutationError,remaining=2,memories,sessions;
    tx.oncomplete=()=>resolve(structuredClone(result));
    tx.onerror=()=>reject(mutationError||tx.error||new Error('Could not save this result.'));
    tx.onabort=()=>reject(mutationError||tx.error||new Error('Saving this result was interrupted.'));
    const loaded=()=>{
      if(--remaining)return;
      try{result=update({store,memories,sessions,settingsStore:withUndo?tx.objectStore('settings'):null});}catch(error){mutationError=error;tx.abort();}
    };
    try{
      const memoryRequest=store.getAll(),sessionRequest=tx.objectStore('sessions').getAll();
      memoryRequest.onsuccess=()=>{memories=memoryRequest.result;loaded();};
      sessionRequest.onsuccess=()=>{sessions=sessionRequest.result;loaded();};
    }catch(error){mutationError=error;tx.abort();}
  });
}
// Validation and insertion share the same write transaction as source edits and
// deletion. A result cannot be re-created from a source deleted during the save.
export async function saveMemoryResult(record,{withUndo=false}={}){
  const saved=clonedResult(record);
  return memoryAndSessionTransaction(({store,memories,sessions,settingsStore})=>{
    validateResultSources(saved,memories,sessions);
    if(withUndo&&memories.some(memory=>memory.id===saved.id))throw new Error('This answer is already saved.');
    store.put(saved);
    if(withUndo){const receipt={id:'last-glasses-undo',before:null,after:saved};settingsStore.put(receipt);return receipt;}
    return saved;
  },{withUndo});
}
export async function attachBriefResearch(origin,researchMemory,{requireExisting=false,withUndo=false}={}){
  if(typeof requireExisting!=='boolean')throw new Error('Choose whether the research is already saved.');
  const question=structuredClone(origin),candidate=clonedResult(researchMemory);
  if(!question||!sameValue(question,linkedOrigin(candidate)))throw new Error('The research does not belong to this reviewed question.');
  return memoryAndSessionTransaction(({store,memories,sessions,settingsStore})=>{
    validateResultSources(candidate,memories,sessions);
    const byId=memories.find(memory=>memory.id===candidate.id),byRun=memories.filter(memory=>memory.runId&&memory.runId===candidate.runId);
    if(byRun.length>1||byId&&byRun.length&&byId.id!==byRun[0].id)throw new Error('The saved research identity conflicts with another result.');
    const existing=byId||byRun[0];
    if(requireExisting&&!existing)throw new Error('The saved research no longer exists. Run new research to attach another result.');
    if(existing&&(existing.kind!=='research'||existing.runId!==candidate.runId||existing.title!==candidate.title||existing.text!==candidate.text||!sameValue(existing.sources,candidate.sources)||!sameValue(linkedOrigin(existing),question)))throw new Error('The saved research changed. Open the current saved result before attaching it.');
    if(existing&&memoryState(existing,memories).status!=='enabled')throw new Error('This saved research is paused, corrected, or historical. Research the question again before attaching it.');
    const research=existing||candidate;
    validateResultSources(research,memories,sessions);
    const source=memories.find(memory=>memory.id===question.memoryId);
    const brief=linkBriefResearch(source,question,research);
    // Same-question follow-ups use scoped parent evidence. Check the prospective
    // linked state too so attachment can never invalidate its own saved sources.
    validateResultSources(research,memories.map(memory=>memory.id===brief.id?brief:memory),sessions);
    if(!existing)store.put(research);
    if(brief.memoryVersion!==source.memoryVersion)store.put(brief);
    let undo=null;
    if(withUndo&&brief.memoryVersion!==source.memoryVersion){undo={id:'last-glasses-undo',before:source,after:brief,...(!existing?{created:research}:{})};settingsStore.put(undo);}
    return {brief,research,...(undo?{undo}:{})};
  },{withUndo});
}
// Only the requested action changes. Reading inside the write transaction keeps
// queued completions and title edits, and never recreates a deleted brief.
async function updateExistingBrief(memoryId,update,{allMemories=false,withUndo=false}={}){
  if(typeof memoryId!=='string'||!memoryId)throw new Error('Choose an existing meeting brief.');
  const db=await openStorage();
  return new Promise((resolve,reject)=>{
    const tx=db.transaction(withUndo?['memories','settings']:['memories'],'readwrite'),store=tx.objectStore('memories');
    let result,mutationError;
    tx.oncomplete=()=>resolve(structuredClone(result));
    tx.onerror=()=>reject(mutationError||tx.error||new Error('Could not update this meeting action.'));
    tx.onabort=()=>reject(mutationError||tx.error||new Error('Updating this meeting action was interrupted.'));
    try{
      const request=allMemories?store.getAll():store.get(memoryId);
      request.onsuccess=()=>{
        try{
          const record=allMemories?request.result.find(memory=>memory.id===memoryId):request.result;
          if(!record)throw new Error('The saved meeting brief no longer exists.');
          const updated=update(record,allMemories?request.result:undefined);
          if(updated.memoryVersion!==record.memoryVersion){
            store.put(updated);
            if(withUndo){
              result={id:'last-glasses-undo',before:structuredClone(record),after:structuredClone(updated)};
              tx.objectStore('settings').put(result);
            }
          }
          if(!result)result=withUndo?null:updated;
        }catch(error){mutationError=error;tx.abort();}
      };
    }catch(error){mutationError=error;tx.abort();}
  });
}
export async function updateBriefAction(memoryId,itemId,done,{expectedStep,withUndo=false}={}){
  if(typeof itemId!=='string'||!itemId)throw new Error('Choose an existing meeting action.');
  if(typeof done!=='boolean')throw new Error('An action completion status must be true or false.');
  // A band confirmation applies only to the exact action shown. Read its
  // snapshot and enabled sources together with the mutation; a queued edit,
  // status change, or deletion must never become a different confirmed action.
  const expected=expectedStep===undefined?undefined:structuredClone(expectedStep);
  if(expected!==undefined&&(!expected||expected.memoryId!==memoryId||expected.itemId!==itemId||!['open','done'].includes(expected.status)||done!==(expected.status==='open')))throw new Error('Confirm the action and completion status shown in the glasses.');
  return updateExistingBrief(memoryId,(record,memories)=>{
    if(expected!==undefined&&!nextStepIsCurrent(expected,memories))throw new Error('This action changed or is no longer available. Review the current action before confirming.');
    return setBriefActionStatus(record,itemId,done);
  },{allMemories:expected!==undefined,withUndo});
}
export async function updateBriefQuestion(memoryId,itemId,resolved,{expectedRecord,withUndo=false}={}){
  if(typeof itemId!=='string'||!itemId)throw new Error('Choose an existing meeting question.');
  if(typeof resolved!=='boolean')throw new Error('A question resolution status must be true or false.');
  const expected=expectedRecord===undefined?undefined:structuredClone(expectedRecord);
  return updateExistingBrief(memoryId,(record,memories)=>{
    if(expected!==undefined&&(!sameValue(record,expected)||memoryState(record,memories).status!=='enabled'))throw new Error('This question changed. Review the current question before acting.');
    return setBriefQuestionStatus(record,itemId,resolved);
  },{allMemories:expected!==undefined,withUndo});
}

/** Restore the prior user state and timestamps atomically. Versions still advance
 * so old device commands and evidence snapshots cannot become valid again. */
export async function undoBriefChange(receipt){
  const undo=structuredClone(receipt);
  if(undo?.id!=='last-glasses-undo'||!undo.after?.id||undo.before!==null&&undo.before?.id!==undo.after.id)throw new Error('There is no action to undo.');
  const db=await openStorage();
  return new Promise((resolve,reject)=>{
    const tx=db.transaction(['memories','settings'],'readwrite'),store=tx.objectStore('memories');
    let result,error,records,saved,remaining=2;
    tx.oncomplete=()=>resolve(structuredClone(result));
    tx.onerror=()=>reject(error||tx.error||new Error('Could not undo this action.'));
    tx.onabort=()=>reject(error||tx.error||new Error('Undo was interrupted.'));
    const loaded=()=>{
      if(--remaining)return;
      try{
        const current=records.find(record=>record.id===undo.after.id);
        if(!sameValue(saved,undo)||!sameValue(current,undo.after)||memoryState(current,records).status!=='enabled')throw new Error('This item changed since the action. Undo cannot overwrite newer work.');
        const removable=undo.before===null?undo.after:undo.created;
        if(removable){
          if(!sameValue(records.find(record=>record.id===removable.id),removable)
            ||memoryDeletionIds(records,removable.id).some(id=>id!==removable.id))throw new Error('This saved answer changed or has newer work attached. Undo cannot remove it.');
          if(records.some(record=>record.id!==undo.after.id&&record.brief?.items?.some(item=>item.researchLinks?.some(link=>link.researchId===removable.id))))throw new Error('This answer is now attached elsewhere. Undo cannot remove it.');
          store.delete(removable.id);
        }
        if(undo.before!==null){
          if(!Number.isSafeInteger(current.memoryVersion)||current.memoryVersion>=Number.MAX_SAFE_INTEGER)throw new Error('This item cannot be updated.');
          result={...structuredClone(undo.before),memoryVersion:current.memoryVersion+1};store.put(result);
        }else result=null;
        tx.objectStore('settings').delete(undo.id);
      }catch(cause){error=cause;tx.abort();}
    };
    const memoryRequest=store.getAll(),receiptRequest=tx.objectStore('settings').get(undo.id);
    memoryRequest.onsuccess=()=>{records=memoryRequest.result;loaded();};
    receiptRequest.onsuccess=()=>{saved=receiptRequest.result;loaded();};
  });
}
export async function updateBriefItem(memoryId,itemId,patch){
  if(typeof itemId!=='string'||!itemId)throw new Error('Choose an existing meeting brief item.');
  if(!patch||typeof patch!=='object'||Array.isArray(patch)||Object.keys(patch).some(key=>!['text','owner','due'].includes(key)))throw new Error('Only the item text, owner, and due date can be edited.');
  const changes=structuredClone(patch);
  return updateExistingBrief(memoryId,record=>editReviewedBriefItem(record,itemId,changes));
}
// Read/modify/write in one transaction: stale UI objects cannot overwrite a
// rename/mark, and an upload finishing after deletion cannot recreate a meeting.
async function updateExistingSession(sessionId,update,signal) {
  const abortError=()=>new DOMException('Live context cancelled.','AbortError');
  if(signal?.aborted)throw abortError();
  const db=await openStorage();
  if(signal?.aborted)throw abortError();
  return new Promise((resolve,reject)=>{
    const tx=db.transaction(['sessions'],'readwrite'),store=tx.objectStore('sessions');
    let result,mutationError,settled=false;
    const settle=(error)=>{if(settled)return;settled=true;signal?.removeEventListener('abort',cancel);error?reject(error):resolve(result);};
    const cancel=()=>{mutationError=abortError();try{tx.abort();}catch{/* A committed transaction keeps confirmed text. */}};
    tx.oncomplete=()=>settle();
    tx.onerror=()=>settle(mutationError||tx.error||new Error('Could not save live context.'));
    tx.onabort=()=>settle(mutationError||tx.error||new Error('Saving live context was interrupted.'));
    signal?.addEventListener('abort',cancel,{once:true});
    const request=store.get(sessionId);
    request.onsuccess=()=>{
      try{
        if(signal?.aborted)throw abortError();
        if(!request.result)throw new Error('The meeting no longer exists.');
        result=update(request.result);
        if(result!==request.result)store.put(result);
      }catch(error){mutationError=error;tx.abort();}
    };
  });
}
export async function appendLiveSegment(sessionId,segment,text,signal) {
  return updateExistingSession(sessionId,session=>appendLiveContext(session,segment,text),signal);
}
export async function setLiveState(sessionId,value) {
  const state=typeof value==='string'?{state:value}:value;
  if(!state||!['active','paused','stopped','interrupted'].includes(state.state))throw new Error('Invalid live capture state.');
  const updatedAt=state.updatedAt==null?new Date().toISOString():new Date(state.updatedAt).toISOString();
  return updateExistingSession(sessionId,session=>({...session,...(state.state==='active'&&session.contextEpoch==null?{contextEpoch:0}:{}),liveStatus:{state:state.state,
    runId:typeof state.runId==='string'?state.runId:session.liveStatus?.runId||null,updatedAt}}));
}
export async function addMark(sessionId,mark) {
  if(!mark?.id)throw new Error('A mark needs a stable identity.');
  return updateExistingSession(sessionId,session=>{
    const marks=session.marks||[];
    return marks.some(item=>item.id===mark.id)?session:{...session,marks:[...marks,{...mark}]};
  });
}
export async function deleteMemory(id) {
  return transaction(['memories'],'readwrite',(tx,fail)=>{
    const store=tx.objectStore('memories'),request=store.getAll();let removed=[];
    request.onsuccess=()=>{try{removed=memoryDeletionIds(request.result,id);removeAndPrune(store,request.result,removed);}catch(error){fail(error);}};
    return ()=>removed;
  });
}
function removeAndPrune(store,memories,removed){
  const removedIds=new Set(removed);
  for(const id of removed)store.delete(id);
  for(const memory of memories){
    if(removedIds.has(memory.id)||memory.kind!=='meeting-brief'||!memory.brief?.items?.some(item=>item.researchLinks?.some(link=>removedIds.has(link?.researchId))))continue;
    const updated=pruneBriefResearchLinks(memory,removed);
    if(updated.memoryVersion!==memory.memoryVersion)store.put(updated);
  }
}
export async function addChunk(clipId,blob) { return transaction(['chunks'],'readwrite',tx=>tx.objectStore('chunks').add({clipId,blob})); }
export async function finishClip(clip) {
  return transaction(['clips','chunks'],'readwrite',tx=>{
    tx.objectStore('clips').put(clip);
    const request=tx.objectStore('chunks').index('clipId').openCursor(IDBKeyRange.only(clip.id));
    request.onsuccess=()=>{const cursor=request.result; if(cursor){cursor.delete();cursor.continue();}};
  });
}
export async function saveTranscription(session,clip) {
  return transaction(['sessions','clips'],'readwrite',tx=>{
    tx.objectStore('sessions').put(session);
    tx.objectStore('clips').put(clip);
  });
}
export async function recoverClips() {
  const clips=await all('clips');
  const incomplete=clips.filter(c=>c.status==='recording');
  for(const clip of incomplete) {
    const chunks=await transaction(['chunks'],'readonly',tx=>{const r=tx.objectStore('chunks').index('clipId').getAll(clip.id);return ()=>r.result;});
    if(chunks.length) {
      const blob=new Blob(chunks.map(c=>c.blob),{type:chunks[0].blob.type||clip.mimeType||'audio/webm'});
      await finishClip({...clip,blob,mimeType:blob.type,status:'recovered',durationMs:null});
    } else await remove('clips',clip.id);
  }
  return incomplete.length;
}
export async function deleteSession(id) {
  return transaction(['sessions','clips','chunks','memories'],'readwrite',(tx,fail)=>{
    let removed=[];
    tx.objectStore('sessions').delete(id);
    const memoryStore=tx.objectStore('memories'),memories=memoryStore.getAll();
    memories.onsuccess=()=>{
      try{
        const roots=memories.result.filter(memory=>sourceSessionIds(memory).includes(id)).map(memory=>memory.id);
        removed=memoryDeletionIds(memories.result,roots);removeAndPrune(memoryStore,memories.result,removed);
      }catch(error){fail(error);}
    };
    const request=tx.objectStore('clips').openCursor();
    request.onsuccess=()=>{
      const cursor=request.result;
      if(!cursor)return;
      if(cursor.value.sessionId===id||cursor.value.relatedSessionIds?.includes(id)){
        const chunks=tx.objectStore('chunks').index('clipId').openCursor(IDBKeyRange.only(cursor.value.id));
        chunks.onsuccess=()=>{const c=chunks.result;if(c){c.delete();c.continue();}};
        cursor.delete();
      }
      cursor.continue();
    };
    return ()=>removed;
  });
}
