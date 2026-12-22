import {EXAMPLE,isCurrentAnswer} from './core.js';
import {recentLiveContext} from './live-context.js';

const MAX_ITEMS=24,MAX_CONTEXT=40000,KINDS=new Set(['decision','action','question']);
const clone=value=>structuredClone(value);
const now=()=>new Date().toISOString();
const own=(value,key)=>Object.prototype.hasOwnProperty.call(value,key);
function object(value,label){if(!value||typeof value!=='object'||Array.isArray(value))throw new Error(`${label} is invalid.`);return value;}
function text(value,limit,label,{optional=false}={}){
  if(optional&&(value===null||value===undefined||value===''))return null;
  if(typeof value!=='string'||!value.trim()||value.trim().length>limit)throw new Error(`${label} must contain at most ${limit} characters.`);
  return value.trim();
}
function integer(value,label){if(!Number.isSafeInteger(value)||value<0)throw new Error(`${label} is invalid.`);return value;}
function nullable(value,label){return text(value,120,label,{optional:true});}
function validatedSnapshot(snapshot){
  object(snapshot,'Meeting snapshot');
  if(typeof snapshot.context!=='string'||!snapshot.context.trim()||snapshot.context.length>MAX_CONTEXT)throw new Error('Use confirmed meeting context of at most 40,000 characters.');
  const result={sessionId:text(snapshot.sessionId,150,'Meeting identity'),sourceTitle:text(snapshot.sourceTitle||'Meeting',120,'Meeting title'),
    context:snapshot.context,revision:integer(snapshot.revision,'Meeting revision'),createdAt:snapshot.createdAt||now(),
    capturedThroughMs:snapshot.capturedThroughMs??null,capturedThroughAt:snapshot.capturedThroughAt??null};
  if(snapshot.contextEpoch!==undefined)result.contextEpoch=integer(snapshot.contextEpoch,'Meeting context version');
  if(result.capturedThroughMs!==null&&(!Number.isFinite(result.capturedThroughMs)||result.capturedThroughMs<0))throw new Error('Confirmed speech cutoff is invalid.');
  if(result.capturedThroughAt!==null&&(typeof result.capturedThroughAt!=='string'||!Number.isFinite(Date.parse(result.capturedThroughAt))))throw new Error('Confirmed speech cutoff is invalid.');
  return result;
}

/** Freeze the supplied transcript and its identity before requesting a draft. */
export function briefSnapshot(session){
  object(session,'Meeting');
  const cutoff=recentLiveContext(session);
  return validatedSnapshot({sessionId:session.id,sourceTitle:session.title,context:session.transcript,revision:session.revision,
    ...(session.contextEpoch!==undefined?{contextEpoch:session.contextEpoch}:{}),
    capturedThroughMs:cutoff.throughMs??session.capturedThroughMs??null,capturedThroughAt:cutoff.throughAt??session.capturedThroughAt??null,createdAt:now()});
}

function extractedItem(item,context,seen){
  object(item,'Meeting brief item');
  if(!KINDS.has(item.kind))throw new Error('Meeting brief item kind is invalid.');
  const evidence=item.evidence;
  if(typeof evidence!=='string'||!evidence.trim()||evidence.length>600)throw new Error('Every item needs an exact meeting quote of at most 600 characters.');
  const start=integer(item.evidenceStart,'Evidence start'),end=integer(item.evidenceEnd,'Evidence end');
  if(end<=start||end>context.length||context.slice(start,end)!==evidence)throw new Error('An item’s evidence does not match the captured meeting context. Generate a new draft.');
  const owner=nullable(item.owner,'Owner'),due=nullable(item.due,'Due date');
  if(item.kind!=='action'&&(owner!==null||due!==null))throw new Error('Only action items may have an owner or due date.');
  if(owner!==null&&!evidence.includes(owner)||due!==null&&!evidence.includes(due))throw new Error('An extracted owner or due date must appear in its quoted evidence.');
  const id=item.id===undefined?crypto.randomUUID():text(item.id,150,'Brief item identity');
  if(seen.has(id))throw new Error('Meeting brief item identities must be unique.');seen.add(id);
  const body=text(item.text,500,'Brief item');
  return {id,kind:item.kind,text:body,owner,due,evidence,evidenceStart:start,evidenceEnd:end,
    original:{text:body,owner,due},include:true,status:item.kind==='action'?'open':null,authoredBy:'ai',reviewed:false};
}

/** Quote validation establishes provenance, not the truth of a model’s paraphrase. */
export function createBriefDraft(snapshot,response){
  const source=validatedSnapshot(snapshot);object(response,'Meeting brief response');
  if(!Array.isArray(response.items)||response.items.length>MAX_ITEMS)throw new Error('A meeting brief must contain at most 24 items.');
  const seen=new Set(),items=response.items.map(item=>extractedItem(item,source.context,seen));
  const elapsedMs=response.elapsedMs??0;
  if(!Number.isFinite(elapsedMs)||elapsedMs<0)throw new Error('Meeting brief timing is invalid.');
  return {...source,id:crypto.randomUUID(),state:'draft',reviewed:false,sourceSnapshot:source.context,
    provider:response.provider===undefined?'unknown':text(response.provider,120,'Provider'),
    model:response.model===undefined||response.model===null?null:text(response.model,150,'Model'),elapsedMs,
    label:'AI draft · review against the meeting',items};
}

export function briefIsCurrent(draft,session){return isCurrentAnswer(draft,session);}

function editedFields(item,patch,{include=false}={}){
  object(patch,'Brief item edit');
  const allowed=new Set(['text','owner','due',...(include?['include']:[])]),keys=Object.keys(patch);
  if(!keys.length||keys.some(key=>!allowed.has(key)))throw new Error('Brief item edit contains unsupported fields.');
  const changed={};
  if(own(patch,'text'))changed.text=text(patch.text,500,'Brief item');
  if(own(patch,'owner'))changed.owner=nullable(patch.owner,'Owner');
  if(own(patch,'due'))changed.due=nullable(patch.due,'Due date');
  if(own(patch,'include')){if(typeof patch.include!=='boolean')throw new Error('Choose whether to include this item.');changed.include=patch.include;}
  if(item.kind!=='action'&&((changed.owner??item.owner)!==null||(changed.due??item.due)!==null))throw new Error('Only action items may have an owner or due date.');
  return changed;
}
function selectedItem(items,id){
  if(!Array.isArray(items)||items.length>MAX_ITEMS)throw new Error('Meeting brief items are invalid.');
  const matches=items.filter(item=>item?.id===id);
  if(matches.length!==1)throw new Error('This meeting brief item no longer exists.');
  const item=matches[0];if(!KINDS.has(item.kind))throw new Error('Meeting brief item kind is invalid.');return item;
}

export function reviewBriefItem(draft,itemId,patch){
  object(draft,'Meeting brief draft');
  if(draft.state!=='draft'||draft.reviewed===true)throw new Error('Review an unsaved draft before saving.');
  const item=selectedItem(draft.items,itemId),changes=editedFields(item,patch,{include:true});
  const authored=Object.entries(changes).some(([key,value])=>key!=='include'&&item[key]!==value),result=clone(draft);
  result.items=result.items.map(value=>value.id===itemId?{...value,...changes,reviewed:true,
    ...(authored?{authoredBy:'user',editedAt:now()}:{} )}:value);
  return result;
}

export function briefCounts(value){
  const items=Array.isArray(value)?value:value?.brief?.items??value?.items??[];
  const included=items.filter(item=>item.include!==false),actions=included.filter(item=>item.kind==='action'),questions=included.filter(item=>item.kind==='question');
  return {total:included.length,decisions:included.filter(item=>item.kind==='decision').length,actions:actions.length,
    questions:questions.length,open:actions.filter(item=>item.status!=='done').length,
    done:actions.filter(item=>item.status==='done').length,excluded:items.length-included.length,
    unresolved:questions.filter(item=>item.status!=='resolved').length,resolved:questions.filter(item=>item.status==='resolved').length};
}

export function formatBriefText(items){
  const included=items.filter(item=>item.include!==false),sections=[];
  for(const [kind,label,resolved] of [['decision','DECISIONS'],['action','ACTIONS'],['question','OPEN QUESTIONS',false],['question','RESOLVED QUESTIONS',true]]){
    const entries=included.filter(item=>item.kind===kind&&(kind!=='question'||(item.status==='resolved')===resolved));
    if(entries.length)sections.push(`${label}\n${entries.map(item=>kind==='action'?`${item.status==='done'?'[x]':'[ ]'} ${item.text}\nOwner: ${item.owner||'Not specified'} · Due: ${item.due||'Not specified'}`:`• ${item.text}`).join('\n\n')}`);
  }
  return sections.join('\n\n');
}

export function briefToMemory(draft){
  object(draft,'Meeting brief draft');
  if(draft.state!=='draft'||draft.reviewed===true)throw new Error('Save an unsaved reviewed draft.');
  const source=validatedSnapshot(draft);
  if(!Array.isArray(draft.items)||draft.items.length>MAX_ITEMS)throw new Error('Meeting brief items are invalid.');
  const items=clone(draft.items).filter(item=>item.include!==false);
  if(!items.length)throw new Error('Include at least one item before saving this brief.');
  if(items.length>MAX_ITEMS)throw new Error('A meeting brief must contain at most 24 items.');
  const reviewedAt=now();
  const seen=new Set();
  for(const item of items){
    // Reviewed text may differ; the original extraction quote must still match.
    extractedItem({...item,text:item.original?.text??item.text,owner:item.original?.owner??null,due:item.original?.due??null},source.context,seen);
    editedFields(item,{text:item.text,owner:item.owner,due:item.due});item.reviewed=true;
  }
  return {id:crypto.randomUUID(),kind:'meeting-brief',memoryType:'note',enabled:true,memoryVersion:0,
    runId:draft.id,briefId:draft.id,title:`Next steps · ${source.sourceTitle}`.slice(0,120),text:formatBriefText(items),
    brief:{id:draft.id,reviewed:true,reviewedAt,items,source:clone(source),provider:draft.provider,model:draft.model,
      elapsedMs:draft.elapsedMs,label:draft.label,createdAt:draft.createdAt},
    sessionId:source.sessionId,revision:source.revision,...(source.contextEpoch!==undefined?{contextEpoch:source.contextEpoch}:{}),
    capturedThroughMs:source.capturedThroughMs,capturedThroughAt:source.capturedThroughAt,
    sourceTitle:source.sourceTitle,sourceSnapshot:source.context,label:draft.provider==='example'?'Reviewed example meeting brief':'Reviewed meeting brief',createdAt:reviewedAt};
}

function reviewedRecord(record){
  object(record,'Saved meeting brief');
  if(record.kind!=='meeting-brief'||record.brief?.reviewed!==true||!Array.isArray(record.brief.items)||record.brief.items.length>MAX_ITEMS)throw new Error('This saved memory is not a reviewed meeting brief.');
  if(record.memoryVersion!==undefined)integer(record.memoryVersion,'Memory version');return record;
}
function changedRecord(record,itemId,changes){
  if((record.memoryVersion??0)>=Number.MAX_SAFE_INTEGER)throw new Error('Memory version is too large.');
  const result=clone(record),updatedAt=now();
  result.brief.items=result.brief.items.map(item=>item.id===itemId?{...item,...changes}:item);
  result.text=formatBriefText(result.brief.items);result.memoryVersion=(record.memoryVersion??0)+1;result.updatedAt=updatedAt;return result;
}

export function setBriefActionStatus(record,itemId,done){
  reviewedRecord(record);if(typeof done!=='boolean')throw new Error('Action completion must be true or false.');
  const item=selectedItem(record.brief.items,itemId);
  if(item.kind!=='action'||!['open','done'].includes(item.status))throw new Error('Only a tracked action can be marked complete.');
  const status=done?'done':'open';if(item.status===status)return clone(record);
  const statusUpdatedAt=now();return changedRecord(record,itemId,{status,completedAt:done?statusUpdatedAt:null,statusUpdatedAt});
}

export function editReviewedBriefItem(record,itemId,patch){
  reviewedRecord(record);const item=selectedItem(record.brief.items,itemId),changes=editedFields(item,patch);
  if(!Object.entries(changes).some(([key,value])=>item[key]!==value))return clone(record);
  const questionChanged=item.kind==='question'&&own(changes,'text')&&changes.text!==item.text;
  if(questionChanged&&(!Number.isSafeInteger(item.researchVersion??0)||(item.researchVersion??0)<0||(item.researchVersion??0)>=Number.MAX_SAFE_INTEGER))throw new Error('Question research version is invalid.');
  return changedRecord(record,itemId,{...changes,reviewed:true,authoredBy:'user',editedAt:now(),
    ...(questionChanged?{researchVersion:(item.researchVersion??0)+1}:{})});
}

export function setBriefQuestionStatus(record,itemId,resolved){
  reviewedRecord(record);if(typeof resolved!=='boolean')throw new Error('Question resolution must be true or false.');
  const item=selectedItem(record.brief.items,itemId);
  if(item.kind!=='question'||![null,undefined,'open','resolved'].includes(item.status))throw new Error('Only a reviewed question can be resolved.');
  const status=resolved?'resolved':'open';if((item.status??'open')===status)return clone(record);
  const statusUpdatedAt=now();return changedRecord(record,itemId,{status,resolvedAt:resolved?statusUpdatedAt:null,statusUpdatedAt});
}

/** This fixture is authored example content and never calls a model. */
export function createExampleBrief(session=EXAMPLE){
  const snapshot=briefSnapshot(session),quote=value=>{const evidenceStart=snapshot.context.indexOf(value);return {evidence:value,evidenceStart,evidenceEnd:evidenceStart+value.length};};
  const items=[
    {kind:'decision',text:'Start with short recording, a plain-language explanation, and saving.',owner:null,due:null,
      ...quote('Maya: Let’s start with a short recording, a plain-language explanation, and a way to save it. Continuous listening can wait.')},
    {kind:'action',text:'Sketch the recording controls.',owner:'Jordan',due:'Thursday',
      ...quote('Jordan: I’ll sketch the recording controls for Thursday.')},
    {kind:'question',text:'Who will investigate the offline approach?',owner:null,due:null,
      ...quote('We haven’t decided who will investigate the offline approach.')}
  ];
  const result=createBriefDraft(snapshot,{items,provider:'example',model:null,elapsedMs:0});result.label='Scripted example · meeting brief';
  result.items=result.items.map(item=>({...item,authoredBy:'example'}));return result;
}
