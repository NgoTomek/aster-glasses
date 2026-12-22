/** Reviewed meeting actions for a glanceable, local follow-through view. */
import {memoryState} from './memory-core.js';

const MAX_ITEMS=24,MAX_CONTEXT=40000,MAX_PAGE=170;
const validText=(value,max)=>typeof value==='string'&&Boolean(value.trim())&&value.length<=max;
const integer=value=>Number.isSafeInteger(value)&&value>=0;
const optional=value=>value===undefined||value===null?null:validText(value,120)?value:undefined;
const same=(a,b)=>JSON.stringify(a)===JSON.stringify(b);
const frozenEmpty=()=>Object.freeze([]);

function sourceFor(record,records){
  if(!Array.isArray(records)||record?.kind!=='meeting-brief'||!validText(record.id,150)
    ||records.filter(value=>value?.id===record.id).length!==1||record.brief?.reviewed!==true
    ||!Array.isArray(record.brief.items)||record.brief.items.length>MAX_ITEMS
    ||!integer(record.memoryVersion??0)||!validText(record.brief.id,150)||record.brief.id!==record.briefId)return null;
  const source=record.brief.source;
  if(!source||!validText(source.context,MAX_CONTEXT)||source.context!==record.sourceSnapshot
    ||!validText(source.sessionId,150)||source.sessionId!==record.sessionId
    ||!validText(source.sourceTitle,120)||source.sourceTitle!==record.sourceTitle
    ||!integer(source.revision)||source.revision!==record.revision
    ||source.contextEpoch!==record.contextEpoch
    ||source.contextEpoch!==undefined&&!integer(source.contextEpoch))return null;
  try{if(memoryState(record,records).status!=='enabled')return null;}catch{return null;}
  return source;
}

function snapshotFor(record,item,source){
  if(!source||item?.kind!=='action'||item.reviewed!==true||item.include===false
    ||item.include!==undefined&&typeof item.include!=='boolean'||!validText(item.id,150)
    ||record.brief.items.filter(value=>value?.id===item.id).length!==1
    ||!['open','done'].includes(item.status)||!validText(item.text,500)
    ||!validText(item.evidence,600)||!integer(item.evidenceStart)||!integer(item.evidenceEnd)
    ||item.evidenceEnd<=item.evidenceStart||source.context.slice(item.evidenceStart,item.evidenceEnd)!==item.evidence
    ||item.evidenceEnd>source.context.length)return null;
  const owner=optional(item.owner),due=optional(item.due);
  if(owner===undefined||due===undefined)return null;
  const result={memoryId:record.id,itemId:item.id,text:item.text,owner,due,
    sourceTitle:source.sourceTitle,sessionId:source.sessionId,status:item.status,version:record.memoryVersion??0,
    // Exact canonical content, including the captured source, avoids a lossy or collision-prone guard.
    contentKey:JSON.stringify([record.brief.id,source.sessionId,source.sourceTitle,source.revision,
      source.contextEpoch??null,source.context,item.id,item.text,owner,due,item.status,
      item.evidence,item.evidenceStart,item.evidenceEnd,record.memoryVersion??0]),
    evidence:item.evidence,evidenceStart:item.evidenceStart,evidenceEnd:item.evidenceEnd};
  return Object.freeze(result);
}

/** Invalid, missing, paused, historical, or replaced source records produce no actionable snapshot. */
export function nextStepSnapshot(record,itemId,records=[record]){
  const source=sourceFor(record,records);
  if(!source||!validText(itemId,150))return null;
  return snapshotFor(record,record.brief.items.find(item=>item?.id===itemId),source);
}

function filteredSteps(records,{sessionId=null,status='open'}={}){
  if(!Array.isArray(records)||!['open','done','all'].includes(status)
    ||sessionId!==null&&!validText(sessionId,150))return [];
  const results=[];
  for(const record of records){
    if(sessionId!==null&&record?.sessionId!==sessionId)continue;
    const source=sourceFor(record,records);
    if(!source)continue;
    for(const item of record.brief.items){
      if(status!=='all'&&item?.status!==status)continue;
      const snapshot=snapshotFor(record,item,source);
      if(snapshot)results.push(snapshot);
    }
  }
  return results;
}

const windowLimit=(value,fallback)=>integer(value)?Math.min(value,MAX_ITEMS):fallback;

/** Stable input order; a supplied meeting identity filters rather than reprioritises. */
export function reviewedNextSteps(records,{sessionId=null,status='open',limit=8,offset=0}={}){
  const count=windowLimit(limit,8),start=integer(offset)?offset:0;
  if(!count)return frozenEmpty();
  return Object.freeze(filteredSteps(records,{sessionId,status}).slice(start,start+count));
}

/** All matching actions are counted; paging never silently hides a remaining action. */
export function nextStepWindow(records,{sessionId=null,status='open',limit=6,offset=0}={}){
  const all=filteredSteps(records,{sessionId,status}),count=windowLimit(limit,6);
  // A stale offset can occur after a task is completed. Clamp it to the final available group.
  const requested=integer(offset)?offset:0;
  const start=count&&all.length?Math.min(requested,Math.floor((all.length-1)/count)*count):0;
  const steps=Object.freeze(all.slice(start,start+count));
  return Object.freeze({steps,total:all.length,offset:start,
    hasMore:count>0&&start+steps.length<all.length,hasPrevious:start>0});
}

/** Revalidate the complete displayed snapshot immediately before changing an action. */
export function nextStepIsCurrent(snapshot,records){
  if(!snapshot||!Array.isArray(records))return false;
  const matches=records.filter(record=>record?.id===snapshot.memoryId);
  if(matches.length!==1)return false;
  const current=nextStepSnapshot(matches[0],snapshot.itemId,records);
  if(!current)return false;
  return Object.keys(current).every(key=>same(snapshot[key],current[key]));
}

function rawPages(value){
  const pages=[];
  for(let start=0;start<value.length;){
    let end=Math.min(start+MAX_PAGE,value.length);
    // UTF-16 offsets remain exact while an emoji is kept together on the display.
    if(end<value.length&&/[\uD800-\uDBFF]/.test(value[end-1])&&/[\uDC00-\uDFFF]/.test(value[end]))end--;
    if(end<value.length&&value[end-1]==='\r'&&value[end]==='\n')end--;
    if(end<value.length){
      const recentStart=Math.max(start,end-30),breaks=[...value.slice(recentStart,end).matchAll(/\s/g)];
      if(breaks.length)end=recentStart+breaks.at(-1).index+1;
      if(value[end-1]==='\r'&&value[end]==='\n')end--;
    }
    const breaks=[...value.slice(start,end).matchAll(/\r\n|[\r\n\u2028\u2029]/g)];
    if(breaks.length>4)end=start+breaks[3].index+breaks[3][0].length;
    pages.push(value.slice(start,end));start=end;
  }
  return pages;
}

/** Cards reproduce reviewed values. They do not infer ownership or interpret a relative due date. */
export function nextStepPages(snapshot){
  if(!snapshot||!validText(snapshot.text,500)||!validText(snapshot.evidence,600)
    ||optional(snapshot.owner)===undefined||optional(snapshot.due)===undefined)return frozenEmpty();
  const cards=[];
  for(const [kind,label,value] of [
    ['action','Reviewed action',snapshot.text],['owner','Reviewed owner',snapshot.owner??'Not assigned'],
    ['due','Reviewed due',snapshot.due??'Not set'],['quote','Original meeting quote',snapshot.evidence]
  ])for(const text of rawPages(value))cards.push(Object.freeze({kind,label,text}));
  return Object.freeze(cards);
}

/** Short literal metadata stays beside a short action; fuller cards keep their own metadata pages. */
export function nextStepDisplayPages(snapshot){
  const cards=nextStepPages(snapshot);
  if(!cards.length)return cards;
  const owner=snapshot.owner??'Not assigned',due=snapshot.due??'Not set';
  const detail=`Owner: ${owner}\nDue: ${due}`;
  if(detail.length>90||/[\r\n\u000B\u000C\u0085\u2028\u2029]/.test(owner)
    ||/[\r\n\u000B\u000C\u0085\u2028\u2029]/.test(due))return cards;
  // Detail already contains one line break. Leave long or multiline action cards unobstructed.
  if(cards.some(card=>card.kind==='action'&&(card.text.length+detail.length>110
    ||/[\r\n\u000B\u000C\u0085\u2028\u2029]/.test(card.text))))return cards;
  return Object.freeze(cards.filter(card=>card.kind==='action'||card.kind==='quote')
    .map(card=>card.kind==='action'?Object.freeze({...card,detail}):card));
}
