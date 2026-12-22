export const EXAMPLE = {
  id:'example-meeting', title:'A calmer kind of assistant', kind:'example', revision:1,
  createdAt:'2026-09-29T09:30:00.000Z', marks:[],
  transcript: 'Maya: We want the assistant to help in the moment, without pulling someone out of the conversation.\n\nAlex: Could we use RAG to bring back things they saved before? I don’t want people repeating the same background every time.\n\nMaya: Yes, but show which saved note an answer came from. If it’s a guess, say so.\n\nJordan: Latency is my concern. If I ask what a term means and the answer arrives after the discussion moves on, it’s too late.\n\nAlex: We could keep saved notes on the phone. Research would still need a connection.\n\nMaya: Let’s start with a short recording, a plain-language explanation, and a way to save it. Continuous listening can wait.\n\nJordan: I’ll sketch the recording controls for Thursday. We haven’t decided who will investigate the offline approach.\n\nMaya: Agreed. And the person should always be able to see and delete what the assistant remembers.'
};
export const EXAMPLE_ANSWERS = {
  context: {
    question:'What is this meeting about?',
    answer:'The team is shaping an assistant that helps during a conversation. The first agreed flow is a short recording → an explanation → a saved note.\n\nThe main concerns are slow answers and whether people can trust the source. Jordan will sketch recording controls for Thursday; the offline approach still has no owner.',
    sources:[], label:'Scripted example · meeting context'
  },
  term: {
    question:'What does RAG mean here?',
    answer:'RAG means retrieval-augmented generation. The assistant first finds relevant saved information, then uses it to help answer a question.\n\nHere, Alex is suggesting that it retrieve your earlier notes so you don’t have to repeat background. Maya adds a requirement: show the note that supported the answer. Retrieval can help, but doesn’t guarantee a correct answer.',
    sources:[{title:'Original RAG paper · Lewis et al.',url:'https://arxiv.org/abs/2005.11401'}],label:'Scripted example · explanation'
  },
  summary: {
    question:'Recap this meeting',
    answer:'DECIDED\nStart with short recording, explanation, and saving. Continuous listening is deferred.\n\nACTION\nJordan will sketch recording controls for Thursday. The excerpt does not specify a calendar date.\n\nSTILL OPEN\nWho will investigate offline access? How quickly can the assistant respond?\n\nREQUIREMENT\nPeople should see sources and be able to inspect and delete saved memory.',
    sources:[],label:'Scripted example · recap'
  }
};
export function escapeHTML(value='') { return String(value).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])); }
export function safeURL(value) { try { const u=new URL(value); return ['https:','http:'].includes(u.protocol) && !u.username && !u.password ? u.href : ''; } catch { return ''; } }
// Render only a small set of inline Markdown. All other text remains escaped.
export function formatAnswerHTML(text) {
  const source=String(text||''),pattern=/\[([^\]\n]{1,300})\]\((https?:\/\/[^\s<>()]{1,2048})\)|\*\*([^*\n]{1,500})\*\*|`([^`\n]{1,500})`/g;
  let result='',cursor=0;
  for(const match of source.matchAll(pattern)){
    result+=escapeHTML(source.slice(cursor,match.index));
    if(match[1]){const url=safeURL(match[2]);result+=url?`<a href="${escapeHTML(url)}" target="_blank" rel="noopener noreferrer">${escapeHTML(match[1])}</a>`:escapeHTML(match[0]);}
    else result+=match[3]?`<strong>${escapeHTML(match[3])}</strong>`:`<code>${escapeHTML(match[4])}</code>`;
    cursor=match.index+match[0].length;
  }
  return result+escapeHTML(source.slice(cursor));
}
export function plainAnswerText(text){return String(text||'').replace(/\[([^\]\n]+)\]\(https?:\/\/[^\s<>()]+\)/g,'$1').replace(/\*\*([^*\n]+)\*\*/g,'$1').replace(/`([^`\n]+)`/g,'$1');}
export function formatTime(ms=0) { const seconds=Math.floor(Math.max(0,ms)/1000); return `${Math.floor(seconds/60).toString().padStart(2,'0')}:${(seconds%60).toString().padStart(2,'0')}`; }
export function dateLabel(value) { return new Date(value).toLocaleDateString('en-GB',{day:'numeric',month:'short'}); }
export function paragraphs(text) { return String(text||'').split(/\n\s*\n/).filter(s=>s.trim()); }
export function paginate(text,limit=170) {
  const pages=[]; let page='';
  for(const word of String(text||'').split(/\s+/).filter(Boolean)) {
    if(page && (page+' '+word).length>limit) { pages.push(page); page=''; }
    if(word.length>limit) { if(page) { pages.push(page); page=''; } for(let i=0;i<word.length;i+=limit) pages.push(word.slice(i,i+limit)); }
    else page+=(page?' ':'')+word;
  }
  if(page) pages.push(page); return pages.length?pages:['Nothing to show yet.'];
}
export function rankMemories(memories,query) {
  const words=[...new Set(String(query).toLowerCase().match(/[\p{L}\p{N}]+/gu)||[])];
  return memories.map(memory=>{
    const haystack=`${memory.title} ${memory.text} ${memory.sourceTitle||''}`.toLowerCase();
    const score=words.reduce((total,word)=>total+(haystack.includes(word)?1:0),0);
    return {...memory,score};
  }).filter(m=>!words.length||m.score>0).sort((a,b)=>b.score-a.score||b.createdAt.localeCompare(a.createdAt));
}
export function isCurrentAnswer(answer,session) {
  if(!answer||!session||answer.sessionId!==session.id)return false;
  const hasEpoch=value=>Number.isSafeInteger(value)&&value>=0;
  if(hasEpoch(answer.contextEpoch)&&hasEpoch(session.contextEpoch))return answer.contextEpoch===session.contextEpoch&&answer.revision<=session.revision;
  return answer.revision===session.revision;
}
export function contextHasNewerSpeech(answer,session) { return isCurrentAnswer(answer,session)&&session.revision>answer.revision; }
export function newMeeting(title='Untitled meeting') { return {id:crypto.randomUUID(),title:title.trim().slice(0,120)||'Untitled meeting',kind:'meeting',createdAt:new Date().toISOString(),transcript:'',revision:0,contextEpoch:0,marks:[]}; }
export function answerToMemory(answer,session) {
  return {id:crypto.randomUUID(),title:answer.question,text:answer.answer,sources:answer.sources||[],label:answer.label,sessionId:answer.sessionId,sourceTitle:session.title,sourceSnapshot:answer.context,revision:answer.revision,contextEpoch:answer.contextEpoch,capturedThroughMs:answer.capturedThroughMs,capturedThroughAt:answer.capturedThroughAt,createdAt:new Date().toISOString()};
}
// One writing tab keeps live recording chunks and recovery from competing.
export function claimWorkspace(locks=globalThis.navigator?.locks) {
  if(!locks?.request)return Promise.reject(new Error('This browser does not support workspace locking. Use a current browser to save and record.'));
  return new Promise((resolve,reject)=>{
    locks.request('aster-workspace-writer',{ifAvailable:true},lock=>{
      if(!lock){resolve({acquired:false,release:()=>{}});return;}
      return new Promise(release=>resolve({acquired:true,release}));
    }).catch(reject);
  });
}
