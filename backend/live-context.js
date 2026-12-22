const MAX_TRANSCRIPT=40000,MAX_RECENT_CONTEXT=12000;

function timestamp(value){
  if(value==null||value==='')return null;
  const time=new Date(value).getTime();
  return Number.isFinite(time)?new Date(time).toISOString():null;
}
function elapsed(value,fallback){
  if(value==null)return fallback;
  if(!Number.isFinite(value)||value<0)throw new Error('Live segment timing is invalid.');
  return Math.round(value);
}
function segmentMetadata(segment){
  if(!segment||typeof segment!=='object')throw new Error('Live segment metadata is missing.');
  const runId=typeof segment.runId==='string'?segment.runId.trim():'';
  const sequence=Number.isSafeInteger(segment.sequence)&&segment.sequence>=0?segment.sequence:null;
  const suppliedId=typeof segment.id==='string'?segment.id.trim():'';
  if(!suppliedId&&(!runId||sequence===null))throw new Error('Live segments need a stable identity.');
  if(suppliedId.length>300||runId.length>150)throw new Error('Live segment identity is too long.');
  const startMs=elapsed(segment.startMs,0),durationMs=elapsed(segment.durationMs,0);
  const endMs=elapsed(segment.endMs,startMs+durationMs);
  if(endMs<startMs)throw new Error('Live segment timing is invalid.');
  const startedAt=timestamp(segment.startedAt)||timestamp(segment.createdAt);
  const endedAt=timestamp(segment.endedAt)||(startedAt?new Date(Date.parse(startedAt)+endMs-startMs).toISOString():null);
  if(startedAt&&endedAt&&Date.parse(endedAt)<Date.parse(startedAt))throw new Error('Live segment timing is invalid.');
  return {id:suppliedId||`${runId}:${sequence}`,runId:runId||null,sequence,startMs,endMs,
    durationMs:endMs-startMs,startedAt,endedAt,createdAt:startedAt};
}
function label(entry){
  const seconds=Math.floor(entry.startMs/1000);
  return `[Live · ${String(Math.floor(seconds/60)).padStart(2,'0')}:${String(seconds%60).padStart(2,'0')}] ${entry.text}`;
}

/** Pure append; only confirmed text/metadata is retained, never audio. */
export function appendLiveContext(session,segment,text){
  if(!session?.id)throw new Error('The meeting no longer exists.');
  if(typeof text!=='string')throw new Error('Live transcription must be text.');
  const speech=text.trim();
  if(!speech)return session;
  const entry=segmentMetadata(segment),entries=Array.isArray(session.liveEntries)?session.liveEntries:[];
  if(entries.some(existing=>existing.id===entry.id||(entry.runId&&entry.sequence!==null&&existing.runId===entry.runId&&existing.sequence===entry.sequence)))return session;
  entry.text=speech;
  const transcript=[session.transcript||'',label(entry)].filter(Boolean).join('\n\n');
  if(transcript.length>MAX_TRANSCRIPT)throw new Error('This meeting’s context is full. Start a new meeting to continue live context.');
  return {...session,transcript,revision:(session.revision||0)+1,liveEntries:[...entries,entry]};
}

/** A window ending at the most recent confirmed speech, not at request time. */
export function recentLiveContext(session,recentMs=120000){
  if(!Number.isFinite(recentMs)||recentMs<0)throw new Error('The recent context window must be nonnegative.');
  const entries=(Array.isArray(session?.liveEntries)?session.liveEntries:[])
    .filter(entry=>typeof entry.text==='string'&&entry.text.trim()&&Number.isFinite(entry.endMs));
  if(!entries.length)return {context:'',throughMs:null,throughAt:null,segments:[]};
  // Wall time spans pauses and separate capture runs; older records without it
  // fall back to the latest run's cumulative listening clock.
  const timed=entries.filter(entry=>timestamp(entry.endedAt));
  const latest=timed.length?timed.reduce((a,b)=>Date.parse(a.endedAt)>Date.parse(b.endedAt)?a:b):entries.at(-1);
  const throughAt=timestamp(latest.endedAt),throughMs=latest.endMs;
  const candidates=throughAt?timed.filter(entry=>Date.parse(entry.endedAt)>=Date.parse(throughAt)-recentMs)
    .sort((a,b)=>Date.parse(a.endedAt)-Date.parse(b.endedAt)):
    entries.filter(entry=>entry.runId===latest.runId&&entry.endMs>=throughMs-recentMs&&entry.endMs<=throughMs)
      .sort((a,b)=>a.endMs-b.endMs);
  const segments=[];let budget=MAX_RECENT_CONTEXT;
  for(let i=candidates.length-1;i>=0;i--){
    const entry=candidates[i],line=label(entry),separator=segments.length?2:0;
    if(line.length+separator>budget){
      if(!segments.length){
        const prefix=label({...entry,text:''});
        const text=entry.text.slice(0,Math.max(0,budget-prefix.length));
        segments.unshift({...entry,text,truncated:true});
      }
      break;
    }
    segments.unshift({...entry});budget-=line.length+separator;
  }
  return {context:segments.map(label).join('\n\n'),throughMs,throughAt,segments};
}
