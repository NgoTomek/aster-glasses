import {icon} from './icons.js';
import {EXAMPLE,EXAMPLE_ANSWERS,escapeHTML as e,safeURL,formatAnswerHTML,plainAnswerText,formatTime,dateLabel,paragraphs,paginate,rankMemories,isCurrentAnswer,newMeeting,answerToMemory,claimWorkspace,contextHasNewerSpeech} from './core.js';
import * as storage from './storage.js';
import {Recorder} from './recorder.js';
import {LiveCapture} from './live-capture.js';
import {recentLiveContext} from './live-context.js';
import {streamAnswer} from './research-client.js';
import {relevantMemories,researchSnapshot,initialRun,applyResearchEvent,runIsCurrent,researchToMemory,timingLabel,AnswerCache,dependsOnSession,memoryDeletionIds,displayStreamText,selectBriefResearchMemory} from './research-core.js';
import {TOOL_CATALOG,toolLabel,toolAvailable} from './tools.js';
import {memoryKind,memoryState,selectMemoryEvidence,snapshotMemoryEvidence,memoryEvidenceIsCurrent,createMemoryRecord,personalMemoryToProvider} from './memory-core.js';
import {briefSnapshot,createBriefDraft,briefIsCurrent,reviewBriefItem,briefToMemory,createExampleBrief} from './meeting-brief-core.js';
import {meetingBriefPanelHTML,followThroughHTML,briefItemEditorHTML} from './meeting-brief-ui.js';
import {briefQuestionOrigin,briefOriginIsCurrent,pruneBriefResearchLinks} from './brief-research-core.js';
import {briefResearchComposerHTML,briefResearchResultHTML} from './brief-research-ui.js';
import {glanceHTML,bandControlsHTML} from './glance-ui.js';
import {nextStepSnapshot,nextStepWindow,nextStepIsCurrent,nextStepDisplayPages} from './next-steps-core.js';
import {PairingClient} from './pairing-client.js';
import {CompanionAccess,hostedStreamEndpoint} from './companion-auth.js';

const root=document.querySelector('#app'),dialog=document.querySelector('#dialog');
let sessions=[],clips=[],memories=[],preferences={id:'preferences',detail:'concise'},current=structuredClone(EXAMPLE);
let view='meeting',editing=false,editDraft='',question='',askMode='context',answer=null,askError='',busy=false,transcribing=null;
let accessClient=null,accessBusy=false,accessError='',statusSerial=0;
let status={configured:false,token:null},storageReady=false,storageError='',recordError='',recording=null,recorder=null,finishing=false;
let search='',hudIndex=0,hudPage=0,hudAnswer=false,requestSerial=0,abortController=null,toastTimer;
let settingsOpen=false,previewOpen=false,hudBrief=null,hudStep=null,hudLatestUndo=null;
let dialogReturnFocus=null;
let wearerPanelKey='',wearerPanelId='';
let wearerDismissed=false,wearerNavigation=0;
function activateWearerSelection(){wearerDismissed=false;wearerNavigation++;}
const hudFlow={menu:null,notice:null,pending:false};
let pairingClient=null,pairingOpen=false,pairingBusy=false,pairingError='',remoteHUDOperations=0;
let pairingState={active:false,phase:'idle',connection:'offline'};
let starting=false,savingAnswer=false,lease=null,captureSerial=0;
let liveDraft=null,meetingStage='',savingResearch=false,streamPaintTimer=null;
let liveController=null,liveStarting=false,liveGeneration=0,liveIntent='',liveError='',liveStatusQueue=Promise.resolve(),liveDownload=null;
let askUseMemory=false,memoryFilter='all',savingMemoryAssistant=false;
const memoryAssistant={query:'',run:null,busy:false,controller:null,serial:0};
const answerCache=new AnswerCache();
const research={query:'',speed:'quick',useContext:false,useMemory:false,useOriginContext:true,briefOrigin:null,followup:null,run:null,busy:false,controller:null,serial:0,startedAt:0};
const briefWorkspace={draft:null,busy:false,serial:0,controller:null,error:'',saving:false,savedId:null,filter:'open',pendingIds:new Set(),attaching:false};
function resetBriefDraft(){briefWorkspace.serial++;briefWorkspace.controller?.abort();briefWorkspace.controller=null;briefWorkspace.busy=false;briefWorkspace.draft=null;briefWorkspace.error='';briefWorkspace.savedId=null;}
function openFollowThrough(){if(editing){toast('Save or cancel your meeting notes first.');return;}hudStep=null;hudFlow.menu=null;hudFlow.notice=null;view='follow-through';render();}
function renderFollowThrough(){return followThroughHTML({workspace:briefWorkspace,records:memories,filter:briefWorkspace.filter,ready:storageReady,fresh:!briefWorkspace.draft||briefIsCurrent(briefWorkspace.draft,current),newer:briefWorkspace.draft&&contextHasNewerSpeech(briefWorkspace.draft,current),pendingIds:briefWorkspace.pendingIds,recordState:record=>({sourceCurrent:record.kind==='research'?savedResearchIsCurrent(record):briefIsCurrent(record,selectedSession(record.sessionId)),memoryStatus:memoryState(record,memories).status})});}
async function generateMeetingBrief(){
  if(briefWorkspace.busy||briefWorkspace.saving)return;
  if(editing){toast('Save your meeting notes before generating a brief.');return;}
  if(current.kind!=='example'&&!status.configured){showSettings();return;}
  let snapshot;try{snapshot=briefSnapshot(current);}catch(error){toast(error.message);return;}
  const serial=++briefWorkspace.serial;briefWorkspace.controller=new AbortController();briefWorkspace.busy=true;briefWorkspace.error='';briefWorkspace.draft=null;briefWorkspace.savedId=null;view='follow-through';render();
  try{
    const draft=current.kind==='example'?createExampleBrief(current):createBriefDraft(snapshot,await api('/api/meeting-brief',{context:snapshot.context},'application/json',briefWorkspace.controller.signal));
    if(serial!==briefWorkspace.serial||current.id!==snapshot.sessionId)return;
    briefWorkspace.draft=draft;
  }catch(error){if(serial===briefWorkspace.serial&&error.name!=='AbortError')briefWorkspace.error=error.message;}
  finally{if(serial===briefWorkspace.serial){briefWorkspace.busy=false;briefWorkspace.controller=null;render();}}
}
async function saveReviewedBrief(){
  if(!storageReady){toast(storageError||'Local storage is unavailable.');return;}
  const draft=briefWorkspace.draft;if(!draft||briefWorkspace.saving)return;
  if(!briefIsCurrent(draft,current)){toast('The meeting was edited. Generate a new brief before saving.');return;}
  const existing=memories.find(memory=>memory.briefId===draft.id);
  if(existing){briefWorkspace.savedId=existing.id;briefWorkspace.filter='open';render();return;}
  if(!draft.items.some(item=>item.include)){toast('Keep at least one item before saving a reviewed brief.');return;}
  const memory=briefToMemory(draft);briefWorkspace.saving=true;render();
  try{
    await storage.saveMemoryResult(memory);memories.unshift(memory);
    if(briefWorkspace.draft?.id===draft.id){briefWorkspace.savedId=memory.id;briefWorkspace.filter='open';}
    personalMemoryChanged();render();toast('Reviewed brief saved. Mark a next step complete when you finish it.');
  }finally{briefWorkspace.saving=false;render();}
}
function updateBriefMemory(updated){memories=memories.map(memory=>memory.id===updated.id?updated:memory);personalMemoryChanged();}
async function toggleReviewedAction(memoryId,itemId,done,options={}){
  if(!storageReady){toast(storageError||'Local storage is unavailable.');return;}
  const key=`${memoryId}:${itemId}`;if(briefWorkspace.pendingIds.has(key))return;
  briefWorkspace.pendingIds.add(key);render();
  try{const receipt=await storage.updateBriefAction(memoryId,itemId,done,{...options,withUndo:true});
    const updated=receipt?.after;if(!updated||!memories.some(memory=>memory.id===memoryId))return null;
    hudLatestUndo=receipt;updateBriefMemory(updated);toast(done?'Marked complete. Undo is available.':'Next step reopened. Undo is available.');return updated;}
  finally{briefWorkspace.pendingIds.delete(key);render();}
}
async function editReviewedBrief(memoryId,itemId,patch){
  if(!storageReady)throw new Error(storageError||'Local storage is unavailable.');
  const key=`${memoryId}:${itemId}`;if(briefWorkspace.pendingIds.has(key))throw new Error('Wait for this item’s current update to finish.');
  briefWorkspace.pendingIds.add(key);render();
  try{updateBriefMemory(await storage.updateBriefItem(memoryId,itemId,patch));}
  finally{briefWorkspace.pendingIds.delete(key);render();}
}
function showBriefItemEditor(itemId,memoryId){
  if(!storageReady){toast(storageError||'Local storage is unavailable.');return;}
  const record=memoryId?memories.find(memory=>memory.id===memoryId):null;
  if(!memoryId&&(briefWorkspace.saving||briefWorkspace.savedId))return;
  const item=(memoryId?record?.brief?.items:briefWorkspace.draft?.items)?.find(item=>item.id===itemId);
  if(!item){toast('This brief item no longer exists.');return;}
  openDialog('Make this useful to you.',briefItemEditorHTML(item,{saved:Boolean(memoryId),memoryId:memoryId||'',draftId:briefWorkspace.draft?.id||''}));dialog.querySelector('textarea')?.focus();
}

function selectedBriefQuestion(memoryId,itemId){
  const record=memories.find(value=>value.id===memoryId),item=record?.brief?.items?.find(value=>value.id===itemId);
  return record?.kind==='meeting-brief'&&record.brief.reviewed&&item?.kind==='question'?{record,item}:null;
}
function prepareBriefResearch(memoryId,itemId){
  if(editing||research.busy||savingResearch||briefWorkspace.attaching){toast('Finish the current research or edit first.');return;}
  const selected=selectedBriefQuestion(memoryId,itemId);
  if(!selected){toast('This reviewed question no longer exists.');return;}
  let origin;try{origin=briefQuestionOrigin(selected.record,itemId);}catch(error){toast(error.message);return;}
  if(!briefOriginIsCurrent(origin,memories)||memoryState(selected.record,memories).status!=='enabled'){toast('Enable the original brief before using it in research.');return;}
  clearResearch();research.briefOrigin=origin;research.useOriginContext=true;research.useContext=false;research.useMemory=false;research.query=selected.item.text;
  hudBrief=null;closeDialog();openResearch();document.querySelector('#research-question')?.focus();
}
function researchMemoryPreview(){return research.useMemory?(research.briefOrigin?selectBriefResearchMemory(memories,research.query,research.briefOrigin):selectMemoryEvidence(memories,research.query)):[];}
function researchRunFromMemory(memory){return {...structuredClone(memory),...(memory.evidence||{}),id:memory.runId||memory.id,question:memory.title,answer:memory.text,state:'complete',context:memory.evidence?.context||'',originalContextSnapshot:memory.sourceSnapshot||'',sourceTitle:memory.sourceTitle,memories:memory.evidence?.memories||[],memoryEvidence:memory.memoryEvidence||memory.evidence?.memoryEvidence||memory.evidence?.memories||[],parentContextEvidence:memory.parentContextEvidence||memory.evidence?.parentContextEvidence||[],briefOrigin:memory.briefOrigin||memory.evidence?.briefOrigin||null,savedMemoryId:memory.id};}
function savedResearchIsCurrent(memory){return memoryState(memory,memories).status==='enabled'&&runIsCurrent(researchRunFromMemory(memory),memory.sessionId?selectedSession(memory.sessionId):current,memories,sessions);}
function openSavedResearch(id){
  if(research.busy||briefWorkspace.attaching){toast('Finish the current research first.');return;}
  const memory=memories.find(value=>value.id===id&&value.kind==='research');if(!memory){toast('This saved answer is unavailable.');return;}
  activateWearerSelection();
  hudFlow.menu=null;hudFlow.notice=null;hudStep=null;
  research.run=researchRunFromMemory(memory);research.followup=null;research.query=memory.title;research.briefOrigin=research.run.briefOrigin;
  research.useContext=false;research.useMemory=false;research.useOriginContext=memory.useOriginContext??Boolean(memory.evidence?.context);hudBrief=null;hudPage=0;openResearch();
}
function researchIsAttached(run=research.run){
  if(!run?.briefOrigin)return false;
  const selected=selectedBriefQuestion(run.briefOrigin.memoryId,run.briefOrigin.itemId),memoryId=run.savedMemoryId||memories.find(value=>value.runId===run.id)?.id;
  return Boolean(memoryId&&selected?.item.researchLinks?.some(link=>link.researchId===memoryId));
}
function canAttachBriefResearch(run=research.run){
  if(!storageReady||run?.state!=='complete'||!run.briefOrigin||!run.sources?.some(source=>safeURL(source.url))||!runIsCurrent(run,current,memories,sessions)||researchIsAttached(run)||briefWorkspace.attaching)return false;
  const savedId=run.savedMemoryId||memories.find(value=>value.runId===run.id)?.id;
  if(savedId){const saved=memories.find(value=>value.id===savedId);if(!saved||!savedResearchIsCurrent(saved)||saved.title!==run.question||saved.text!==run.answer)return false;}
  return true;
}
async function attachBriefResearch({withUndo=false}={}){
  const run=research.run;if(!canAttachBriefResearch(run))return;
  const origin=structuredClone(run.briefOrigin),key=`${origin.memoryId}:${origin.itemId}`;
  if(briefWorkspace.pendingIds.has(key)){toast('Wait for this question’s current update to finish.');return;}
  const savedId=run.savedMemoryId||memories.find(value=>value.runId===run.id)?.id;
  const saved=savedId?memories.find(value=>value.id===savedId):null;
  if(savedId&&!saved){toast('The saved answer was deleted. Research again before attaching it.');return;}
  if(saved&&(saved.title!==run.question||saved.text!==run.answer)){toast('The saved answer changed. Open it again before attaching it.');return;}
  const record=saved||researchToMemory(run);briefWorkspace.attaching=true;briefWorkspace.pendingIds.add(key);render();
  try{
    const result=await storage.attachBriefResearch(origin,record,{requireExisting:Boolean(savedId),withUndo});
    if(research.run?.id!==run.id||!memories.some(value=>value.id===origin.memoryId))return;
    updateBriefMemory(result.brief);
    if(result.undo)hudLatestUndo=result.undo;
    const existing=memories.some(value=>value.id===result.research.id);
    memories=existing?memories.map(value=>value.id===result.research.id?result.research:value):[result.research,...memories];
    research.run.savedMemoryId=result.research.id;personalMemoryChanged();toast('Answer attached with its sources. The question stays open until you resolve it.');
    return true;
  }finally{briefWorkspace.attaching=false;briefWorkspace.pendingIds.delete(key);render();}
}
async function toggleReviewedQuestion(memoryId,itemId){
  if(!storageReady){toast(storageError||'Local storage is unavailable.');return;}
  const selected=selectedBriefQuestion(memoryId,itemId);if(!selected)return;
  const key=`${memoryId}:${itemId}`;if(briefWorkspace.pendingIds.has(key))return;
  const resolved=selected.item.status!=='resolved';briefWorkspace.pendingIds.add(key);render();
  try{updateBriefMemory(await storage.updateBriefQuestion(memoryId,itemId,resolved));toast(resolved?'Question marked resolved by you.':'Question reopened.');}
  finally{briefWorkspace.pendingIds.delete(key);render();}
}
function returnToBriefQuestion(){
  const origin=research.run?.briefOrigin||research.briefOrigin;
  if(origin&&!selectedBriefQuestion(origin.memoryId,origin.itemId)){toast('The original question is unavailable.');return;}
  briefWorkspace.filter='all';hudBrief=null;closeDialog();openFollowThrough();
}

const urls=new Map();
const activeCapture=()=>Boolean(starting||finishing||(recorder&&recorder.state!=='idle')||liveIsActive());
const activeSessionClips=()=>clips.filter(c=>c.sessionId===current.id&&c.blob);
const disabled=value=>value?'disabled':'';
const button=(action,label,name,cls='',attrs='')=>`<button class="button ${cls}" data-action="${action}" ${attrs}>${name?icon(name):''}${label}</button>`;
function toast(message){const node=document.querySelector('#toast');node.textContent=message;node.classList.add('show');clearTimeout(toastTimer);toastTimer=setTimeout(()=>node.classList.remove('show'),4800);}
function failure(error){toast(error?.message||'Something went wrong. Please try again.');}
function clipURL(clip){if(!urls.has(clip.id))urls.set(clip.id,URL.createObjectURL(clip.blob));return urls.get(clip.id);}
function selectedSession(id){return id===EXAMPLE.id?structuredClone(EXAMPLE):sessions.find(s=>s.id===id);}
function formatBytes(bytes){return `${(bytes/1024/1024).toFixed(1)} MB`;}
function sourcesHTML(sources=[]){return sources.map(source=>{const url=safeURL(source.url);return url?`<a class="source-link" href="${e(url)}" target="_blank" rel="noopener noreferrer">${e(source.title||new URL(url).hostname)}${icon('external')}</a>`:'';}).join('');}
function render(){
  const activeInput=document.activeElement;
  const previousFocus=companionFocusReference(activeInput);
  const inputFocus=activeInput?.id&&root.contains?.(activeInput)&&['INPUT','TEXTAREA'].includes(activeInput.tagName)?{id:activeInput.id,start:activeInput.selectionStart,end:activeInput.selectionEnd}:null;
  const previousTranscript=root.querySelector('.transcript');
  const scrollPosition=previousTranscript?{top:previousTranscript.scrollTop,bottom:previousTranscript.scrollHeight-previousTranscript.scrollTop-previousTranscript.clientHeight<24}:null;
  const deviceFocused=Boolean(document.activeElement?.closest('.device,.band-controls'));
  root.innerHTML=`<div class="app-shell">
    <aside class="sidebar" aria-label="Main navigation">
      <div><button class="brand" data-action="workspace" aria-label="Aster workspace">${icon('star')}<span>aster</span></button><div class="brand-sub">A little more present</div></div>
      <nav class="navigation"><button class="nav-item ${view==='meeting'?'active':''}" data-action="workspace" title="Workspace">${icon('spark')}<span>Workspace</span></button><button class="nav-item ${view==='research'?'active':''}" data-action="research" title="Research">${icon('globe')}<span>Research</span></button><button class="nav-item ${view==='memory'?'active':''}" data-action="memory" title="Memory">${icon('book')}<span>Memory</span><span class="nav-count">${memories.length||''}</span></button><button class="nav-item ${view==='follow-through'?'active':''}" data-action="follow-through" title="Follow through">${icon('check')}<span>Follow through</span></button></nav>
      <div class="sidebar-section"><div class="overline">Your moments</div><div class="session-list">
      ${sessions.map(s=>`<button class="session-link ${current.id===s.id&&view==='meeting'?'selected':''}" data-action="session" data-id="${e(s.id)}" ${disabled(activeCapture()&&current.id!==s.id)}>${e(s.title)}<small>${dateLabel(s.createdAt)}</small></button>`).join('')}
      <button class="session-link ${current.kind==='example'&&view==='meeting'?'selected':''}" data-action="example" ${disabled(activeCapture())}>A calmer kind of assistant<small>Example meeting</small></button>
      </div></div>
      <div class="sidebar-bottom"><button class="nav-item pairing-entry" data-action="pairing" aria-label="Connect wearer view" title="Connect wearer view">${icon('glasses')}<span>Connect glasses</span></button><button class="nav-item" data-action="settings" title="Settings">${icon('settings')}<span>Settings & connections</span></button><div class="private-note">${icon('shield')}Saved in this browser</div></div>
    </aside>
    <main class="workspace"><header class="topbar"><div class="breadcrumb">Your assistant <span>/</span> <span>${view==='memory'?'Memory':view==='research'?'Research':view==='follow-through'?'Follow through':'Workspace'}</span></div><div class="top-actions">${activeCapture()&&view!=='meeting'?`<button class="capture-mini" data-action="${liveIsActive()?'live-stop':'stop'}" ${disabled(finishing||liveController?.state==='draining')}><span class="record-dot live"></span><span data-clock>${formatTime(captureElapsed())}</span>${icon('stop')}${liveIsActive()?'Stop listening':'Finish recording'}</button>`:''}<button class="connection" data-action="settings"><span class="status-dot ${status.configured?'ready':''}"></span>${status.authorizationRequired&&!status.authorized?'Unlock your assistant':status.configured?'AI configured':'Connect your AI'}</button><button class="avatar" data-action="settings" title="Your preferences">You</button></div></header>
    ${storageError?`<div class="error-banner" role="alert">${e(storageError)}</div>`:''}
    <div class="content">${view==='meeting'?meetingHTML():view==='research'?researchHTML():view==='follow-through'?renderFollowThrough():memoryHTML()}<footer class="footer-line"><span>Less reaching for your phone. More being here.</span><span>Aster · ${status.authorizationRequired?'Private preview':'Local prototype'}</span></footer></div></main>
  </div>`;
  updateTimer();
  const transcript=root.querySelector('.transcript');if(transcript&&scrollPosition)transcript.scrollTop=scrollPosition.bottom?transcript.scrollHeight:scrollPosition.top;
  if(inputFocus){const input=document.getElementById?.(inputFocus.id);if(input&&!input.disabled){input.focus({preventScroll:true});input.setSelectionRange?.(inputFocus.start,inputFocus.end);}}
  if(previewOpen)renderPreview();
  if(deviceFocused||previewOpen&&(!document.activeElement||document.activeElement===document.body||document.activeElement.isConnected===false))focusHUD();
  if(!document.activeElement||document.activeElement===document.body||document.activeElement.isConnected===false)focusCompanion(previousFocus);
  pairingClient?.publishSoon();
}
function meetingHTML(){return `<div class="page-intro"><div><div class="overline">Your personal assistant</div><h1>Stay in the conversation.</h1><p>Understand the moment. Remember what matters.</p></div>${button('new','New meeting','plus','',disabled(activeCapture()||!storageReady))}</div>
  <div class="main-grid"><div class="main-column">
    <section class="card meeting-card" aria-label="Meeting capture"><div class="card-head"><div><span class="badge ${current.kind==='example'?'example':activeCapture()?'recording':''}">${current.kind==='example'?'Example meeting':liveIsActive()?'Live context':activeCapture()?'Microphone capture':'Your meeting'}</span><h2>${e(current.title)}</h2></div><div>${current.kind!=='example'?`<button class="icon-button" data-action="rename" title="Rename meeting" aria-label="Rename meeting" ${disabled(liveIsActive())}>${icon('edit')}</button><button class="icon-button" data-action="delete-session" title="Delete meeting" aria-label="Delete meeting" ${disabled(activeCapture()||Boolean(transcribing))}>${icon('trash')}</button>`:icon('spark')}</div></div>
      ${captureHTML()}
      ${livePanelHTML()}
      ${recordError?`<div class="record-warning" role="alert">${e(recordError)}</div>`:''}
      <div class="transcript-head"><span class="overline">${icon('file')}Meeting context</span>${!editing?`<button class="button small" data-action="edit-context" ${disabled(Boolean(transcribing)||liveIsActive())}>${icon('edit')}${current.transcript?'Edit':'Add'} notes</button>`:''}</div>
      ${editing?`<div class="editor"><textarea id="context-editor" aria-label="Meeting notes or transcript" maxlength="40000" placeholder="Paste a transcript, or jot down what is being discussed…">${e(editDraft)}</textarea><p class="hint">These notes give Aster context. Use live context to transcribe speech automatically; a saved recording needs explicit transcription.</p><div class="form-actions">${button('cancel-edit','Cancel','','small')}${button('save-context','Save context','check','primary small')}</div></div>`:
      `<div class="transcript">${transcriptHTML()}</div><div class="transcript-footer">${icon('shield')}${current.kind==='example'?'Fictional conversation · no microphone or AI used':liveIsActive()?'Live speech sends automatically · confirmed text saved locally':current.transcript?'Saved locally · you control what gets sent':'Audio stays here until you choose to transcribe it'}</div>`}
      ${current.marks?.length?`<div class="editor">${current.marks.slice(-3).map(m=>`<div class="mark">${icon('bookmark')}<time>${formatTime(m.atMs)}</time> ${e(m.label)}</div>`).join('')}</div>`:''}
    </section>
    <section class="card assistant-panel" aria-label="Ask Aster"><div class="assistant-heading">${icon('star')}A little context, right when you need it.</div><p class="assistant-sub">Ask about this conversation, or look something up.</p>
      <div class="quick-actions">${current.liveEntries?.length?button('quick-recent','What did I miss?','clock','quick-action',disabled(busy||editing)):""}<button class="quick-action" data-action="quick-context" ${disabled(busy||editing)}>${icon('spark')}What’s this about?</button><button class="quick-action" data-action="quick-term" ${disabled(busy||editing)}>${icon('search')}${current.kind==='example'?'Explain “RAG”':'Explain a term'}</button><button class="quick-action" data-action="quick-summary" ${disabled(busy||editing)}>${icon('file')}Meeting recap</button><button class="quick-action" data-action="research-meeting" ${disabled(editing)}>${icon('globe')}Research this</button></div>
      <form id="ask-form" class="ask-form"><textarea id="question" aria-label="Ask Aster" maxlength="2000" placeholder="What would you like to understand?" ${disabled(busy)}>${e(question)}</textarea><div class="ask-toolbar"><select id="ask-mode" class="mode-select" aria-label="Answer source" ${disabled(busy)}><option value="context" ${askMode==='context'?'selected':''}>${'From meeting context'}</option><option value="research" ${askMode==='research'?'selected':''}>Research on the web</option></select><button class="send-button" type="submit" aria-label="Send question" ${disabled(busy||editing)}>${icon('arrow')}</button></div></form>
      ${meetingMemorySelectionHTML()}
      ${liveController?.state==='listening'?button('ask-latest-speech','Include latest speech, then ask','mic','small latest-speech-ask',disabled(busy||editing)):''}
      <p class="ask-disclosure">${status.configured?'Sending shares confirmed meeting context and any selected saved information with OpenAI. Web mode may search the internet.':current.kind==='example'?'Try the example prompts above. Your own questions need an AI connection.':'Connect AI for answers, transcription, and web research. Recording and memory work locally.'}</p>
      ${busy?`<div class="working" role="status"><span class="status-dot"></span><span id="meeting-stage">${e(meetingStage||'Reading the meeting context…')}</span><button class="button small" data-action="cancel-ask">Cancel</button></div>`:''}
      ${askError?`<div class="error-inline" role="alert">${e(askError)}${!status.configured?` <button class="button small" data-action="settings">Set up AI</button>`:''}</div>`:''}
      ${answerHTML()}
    </section>
    ${meetingBriefPanelHTML({session:current,workspace:briefWorkspace,ready:storageReady,editing,records:memories})}
  </div><aside class="right-column" aria-label="Glasses and recordings"><div class="device-label"><span>${icon('glasses')}Your glasses, at a glance</span><button class="icon-button" data-action="preview" title="Open display preview" aria-label="Open display preview">${icon('expand')}</button></div><div class="device-wrap"><div id="device-preview">${deviceHTML()}</div>${bandHTML()}<p class="device-help"><strong>Companion view preview.</strong> Your glasses open their own assistant after pairing. This preview shows the optional phone-selected view.</p></div><section class="side-section"><div class="side-section-head"><h3>Captured moments</h3><span>${activeSessionClips().length.toString().padStart(2,'0')}</span></div>${clipsHTML()}</section></aside></div>`;}
function captureHTML(){
  if(liveIsActive())return '';
  const state=recorder?.state||'idle';
  if(starting&&state==='idle')return '<div class="capture-strip"><span class="working">Preparing your recording…</span></div>';
  if(state==='requesting')return `<div class="capture-strip"><span class="capture-note" style="margin-left:0;max-width:none">Allow microphone access in your browser…</span>${button('stop','Cancel','','small')}</div>`;
  if(finishing||state==='stopping')return '<div class="capture-strip"><span class="working">Saving your recording…</span></div>';
  if(state==='recording'||state==='paused')return `<div class="capture-strip"><span class="record-dot ${state==='recording'?'live':''}"></span><span class="capture-clock" data-clock>${formatTime(recorder.elapsedMs())}</span><span class="record-level" aria-hidden="true"><span id="level"></span></span><button class="icon-button" data-action="${state==='paused'?'resume':'pause'}" aria-label="${state==='paused'?'Resume':'Pause'} recording" title="${state==='paused'?'Resume':'Pause'} recording">${icon(state==='paused'?'play':'pause')}</button>${button('stop','Finish','stop','small')}${button('mark','Mark','bookmark','small')}<span class="capture-note">${state==='paused'?'Paused · microphone still reserved':'Recording this computer’s microphone'}</span></div>`;
  return `<div class="capture-strip"><button class="record-button" data-action="record" ${disabled(!storageReady||Boolean(transcribing))}><span class="record-dot"></span>Record a moment</button><span class="capture-note">${current.kind==='example'?'Starts a new meeting using your microphone':'Start when everyone is ready to be recorded'}</span></div>`;
}
function transcriptHTML(){
  if(!current.transcript)return `<div class="empty-transcript">${icon('mic')}<h3>Start with a moment.</h3><p>Record a short piece of the conversation, then transcribe it. Or add notes to get context right away.</p></div>`;
  return paragraphs(current.transcript).map((line,i)=>{
    const live=line.match(/^\[Live · ([^\]]+)\]\s*([\s\S]+)$/);
    if(live)return `<div class="utterance live-utterance"><span class="speaker-avatar" aria-hidden="true">${e(live[1])}</span><p><span class="live-text-label">Confirmed speech · review wording</span>${e(live[2])}</p></div>`;
    const match=line.match(/^([^:\n]{1,32}):\s*([\s\S]+)$/),speaker=match?match[1]:'Context',text=match?match[2]:line;
    return `<div class="utterance"><span class="speaker-avatar" aria-hidden="true">${e(match?speaker[0]:'·')}</span><p>${match?`<strong>${e(speaker)}</strong>`:''}${e(text)}</p></div>`;
  }).join('');
}
function answerHTML(){
  if(liveDraft&&liveDraft.sessionId===current.id)return `<div class="answer stream-draft"><div class="answer-meta">${icon('spark')}${liveDraft.state==='running'?'Answer coming in…':'Incomplete answer · not saved'}</div><h3>${e(liveDraft.question)}</h3><div class="answer-body">${e(displayStreamText(liveDraft.answer))}</div></div>`;
  if(!answer||answer.sessionId!==current.id)return '';
  const fresh=answerEvidenceCurrent(answer),newer=contextHasNewerSpeech(answer,current),saved=memories.some(m=>m.answerId===answer.id);
  return `<div class="answer" aria-live="polite"><div class="answer-meta">${icon('spark')}${e(answer.label)}${answer.firstTokenMs!=null?`<span class="response-timing">First text ${timingLabel(answer.firstTokenMs)}</span>`:''}</div>${!fresh?'<div class="stale">The meeting or selected saved information changed. Ask again before relying on it.</div>':newer?'<div class="snapshot-note">Newer speech is available. This answer keeps the confirmed context from when you asked.</div>':''}${answer.capturedThroughMs!=null?`<p class="answer-capture-time">${e(answer.contextLabel||'Confirmed meeting context')} · through ${formatTime(answer.capturedThroughMs)}</p>`:''}<h3>${e(answer.question)}</h3><div class="answer-body">${formatAnswerHTML(answer.answer)}</div><div class="answer-sources">${sourcesHTML(answer.sources)}</div>${evidenceHTML(answer.memoryEvidence)}<div class="answer-actions">${button('answer-source','View context','file','small')}${button('save-answer',saved?'Saved to memory':'Remember this',saved?'check':'bookmark','small',disabled(saved||!fresh||!storageReady))}</div></div>`;
}
const hudChoices=[['Understand','spark','quick-context'],['Research','globe','research-meeting'],['Mark moment','bookmark','mark'],['Next steps','check','hud-next-steps']];
const HUD_STEPS_PER_PAGE=3;
function showBriefQuestionPreview(memoryId,itemId){
  const selected=selectedBriefQuestion(memoryId,itemId);if(!selected){toast('This reviewed question is unavailable.');return;}
  activateWearerSelection();
  hudFlow.menu=null;hudFlow.notice=null;hudStep=null;hudBrief={memoryId,itemId};hudPage=0;hudAnswer=false;showPreview();
}
function briefHUDState(){
  const origin=research.run?.briefOrigin;
  const reference=hudBrief||(view==='research'&&hudAnswer&&origin?{memoryId:origin.memoryId,itemId:origin.itemId}:null);
  if(!reference)return null;
  const selected=selectedBriefQuestion(reference.memoryId,reference.itemId);if(!selected)return null;
  const fromRun=!hudBrief&&origin?.memoryId===reference.memoryId&&origin.itemId===reference.itemId;
  const linked=(selected.item.researchLinks||[]).map(link=>memories.find(memory=>memory.id===link.researchId&&memory.kind==='research')).filter(Boolean);
  const memory=linked.at(-1),run=fromRun?research.run:memory?researchRunFromMemory(memory):null;
  const current=run?runIsCurrent(run,currentMeetingForResearch(run),memories,sessions)&&(!memory||fromRun||memoryState(memory,memories).status==='enabled'):true;
  const point=fromRun?origin.text:selected.item.text,pages=paginate(point).map(copy=>({label:'Reviewed question',copy,action:'research',hint:'Pinch to edit a research query'}));
  if(run?.answer){
    const excerpt=plainAnswerText(displayStreamText(run.answer)).slice(0,510);
    for(const copy of paginate(excerpt))pages.push({label:current?run.state==='complete'?'Research answer · excerpt':'Draft · still working':'Historical answer',copy,action:fromRun&&canAttachBriefResearch(run)?'attach':'open-answer',hint:fromRun&&canAttachBriefResearch(run)?'Pinch to attach this sourced answer':'Pinch to open the full answer'});
    const sources=(run.sources||[]).filter(source=>safeURL(source.url)).slice(0,6);
    for(const copy of paginate(sources.length?sources.map((source,i)=>`${i+1}. ${String(source.title||'Source').slice(0,90)} · ${new URL(safeURL(source.url)).hostname}`).join('\n'):'No web citations returned. Factual claims remain unverified.'))pages.push({label:'Sources',copy,action:'open-answer',hint:'Pinch to inspect sources in the workspace'});
  }else pages.push({label:'Not researched yet',copy:'Research this point when you are ready. Review the query and sharing preview before sending it.',action:'research',hint:'Pinch to prepare research'});
  const pointChanged=fromRun&&!briefOriginIsCurrent(origin,memories);
  pages.push(pointChanged?{label:'The question changed',copy:'This answer belongs to earlier wording. Return to the current question before making a decision.',action:'return-point'}:{label:selected.item.status==='resolved'?'Resolved by you':'Your decision',copy:selected.item.status==='resolved'?'You marked this question resolved. Choose Reopen from Actions if more work is needed.':'You decide when this question is settled. Research does not assign an owner or establish a meeting agreement.',action:'resolve'});
  return {...selected,run,memory,reference,pages};
}
function currentMeetingForResearch(run){return run?.sessionId?selectedSession(run.sessionId):current;}
function deviceHTML(){
  return glanceHTML(hudDisplayState());
}
function bandHTML(){return bandControlsHTML({...hudDisplayState(),context:hudFlow.menu?'Choices':'Cards'});}

function hudCanUndo(){return Boolean(hudLatestUndo&&JSON.stringify(memories.find(record=>record.id===hudLatestUndo.after?.id))===JSON.stringify(hudLatestUndo.after));}
async function hudUndo(){
  if(hudIsWorking()||!storageReady||!hudCanUndo())return;
  activateWearerSelection();const navigation=wearerNavigation,receipt=hudLatestUndo;hudFlow.pending=true;refreshHUD();
  try{
    const restored=await storage.undoBriefChange(receipt);
    const removedId=receipt.before===null?receipt.after.id:receipt.created?.id;
    if(removedId){memories=memories.filter(record=>record.id!==removedId);if(research.run?.savedMemoryId===removedId)delete research.run.savedMemoryId;}
    if(restored)updateBriefMemory(restored);else personalMemoryChanged();hudLatestUndo=null;
    if(restored&&hudStep?.snapshot.memoryId===restored.id){const fresh=nextStepSnapshot(restored,hudStep.snapshot.itemId,memories);if(fresh)hudStep.snapshot=fresh;}
    if(navigation===wearerNavigation){hudFlow.menu=null;hudFlow.notice={label:'Action undone',copy:'Your previous state is restored.',action:'read'};}
  }catch(error){if(navigation===wearerNavigation)hudNotice('Could not undo',String(error.message||'Try again.').slice(0,170));}
  finally{hudFlow.pending=false;refreshHUD();}
}
function hudDetails(){
  if(hudIsWorking()||!hudStep||!nextStepIsCurrent(hudStep.snapshot,memories))return;
  const pages=nextStepDisplayPages(hudStep.snapshot);hudPage=Math.max(0,pages.findIndex(page=>page.kind==='quote'));hudFlow.menu=null;refreshHUD();
}
async function completeHUDStep(){
  const target=hudStep;if(!target||!storageReady||!nextStepIsCurrent(target.snapshot,memories))return;
  const expectedStep=structuredClone(target.snapshot),key=`${expectedStep.memoryId}:${expectedStep.itemId}`;
  if(briefWorkspace.pendingIds.has(key))return;
  const done=expectedStep.status!=='done';hudFlow.pending=true;refreshHUD();
  try{
    const updated=await toggleReviewedAction(expectedStep.memoryId,expectedStep.itemId,done,{expectedStep});
    if(hudStep!==target)return;
    if(!updated){hudNotice('Step unavailable','Choose a current step on your phone.');return;}
    const fresh=nextStepSnapshot(updated,expectedStep.itemId,memories);if(fresh)target.snapshot=fresh;
    hudFlow.menu=null;hudFlow.notice={label:done?'Next step complete':'Next step reopened',copy:'Saved locally. Undo is available.',action:'steps-list',list:target.list};
  }catch(error){if(hudStep===target)hudNotice('Could not update',String(error.message||'Try again.').slice(0,170));}
  finally{hudFlow.pending=false;refreshHUD();}
}

function hudIsWorking(){return busy||research.busy||briefWorkspace.attaching||savingAnswer||savingResearch||hudFlow.pending;}
function hudContextKey(){
  if(hudStep)return `step:${hudStep.snapshot.contentKey}:${nextStepIsCurrent(hudStep.snapshot,memories)}`;
  const brief=briefHUDState();
  if(brief)return `brief:${brief.record.id}:${brief.item.id}:${brief.item.researchVersion||0}:${brief.item.status||'open'}:${brief.run?.id||''}:${brief.run?runIsCurrent(brief.run,currentMeetingForResearch(brief.run),memories,sessions):true}`;
  const item=view==='research'?research.run:answer;
  if(hudAnswer&&item?.answer)return `answer:${item.id}:${item.state||'complete'}:${view==='research'?runIsCurrent(item,current,memories,sessions):answerEvidenceCurrent(item)}`;
  return `home:${current.id}:${current.revision}:${current.contextEpoch||0}`;
}
function hudActionChoices(){
  if(hudStep){
    if(!nextStepIsCurrent(hudStep.snapshot,memories))return [{id:'steps-list',label:'Refresh next steps',description:'Return to the current saved list.'}];
    const snapshot=hudStep.snapshot,ready=storageReady&&!briefWorkspace.pendingIds.has(`${snapshot.memoryId}:${snapshot.itemId}`);
    return [{id:'complete-step',label:snapshot.status==='done'?'Reopen next step':'Mark complete',description:'Save locally. Undo is available.',disabled:!ready},{id:'step-source',label:'Original meeting quote',description:'Read the saved source wording.'},{id:'steps-list',label:'Back to next steps'}];
  }
  const brief=briefHUDState(),back={id:'read',label:'Back to reading'};
  if(brief){
    const changed=research.run?.briefOrigin&&!hudBrief&&!briefOriginIsCurrent(research.run.briefOrigin,memories);
    if(changed)return [{id:'return-point',label:'Current question',description:'Return to the reviewed wording.'},back];
    const ready=storageReady&&memoryState(brief.record,memories).status==='enabled'&&!briefWorkspace.pendingIds.has(`${brief.record.id}:${brief.item.id}`);
    const choices=[{id:'research',label:'Research this question',description:'Preview a web search before sending.',disabled:!ready}];
    if(brief.run&&canAttachBriefResearch(brief.run)&&brief.run.id===research.run?.id)choices.push({id:'attach',label:'Attach sourced answer',description:'Save it locally. Keep the question open.'});
    choices.push({id:'resolve',label:brief.item.status==='resolved'?'Reopen question':'Mark resolved',description:'Your decision. Undo is available.',disabled:!ready});
    if(brief.run?.answer)choices.push({id:'open-answer',label:'Full answer & sources',description:'Open the companion workspace.'});
    choices.push(back);return choices;
  }
  const item=view==='research'?research.run:answer;
  if(hudAnswer&&item?.answer){
    const complete=view!=='research'||item.state==='complete',fresh=view==='research'?runIsCurrent(item,current,memories,sessions):answerEvidenceCurrent(item);
    const saved=Boolean(item.savedMemoryId||memories.some(memory=>memory.runId===item.id||memory.answerId===item.id));
    return [{id:'save',label:saved?'Already saved':'Save answer',description:saved?'Kept in your local memory.':!complete?'This answer is incomplete.':!fresh?'Context changed. Ask again first.':'Keep it with its original evidence.',disabled:saved||!complete||!fresh||!storageReady},{id:'open-answer',label:'Full answer & sources',description:'Open the companion workspace.'},back];
  }
  return [];
}
function hudAnswerPages(item){
  const text=plainAnswerText(displayStreamText(item?.answer)),excerpt=text.length>510?`${text.slice(0,507)}…`:text;
  const pages=paginate(excerpt).map(copy=>({copy,label:text.length>510?'Answer · excerpt':'Answer'}));
  const sources=(item?.sources||[]).filter(source=>safeURL(source.url)).slice(0,3);
  if(sources.length)for(const copy of paginate(sources.map(source=>`${String(source.title||'Source').slice(0,70)} · ${new URL(safeURL(source.url)).hostname}`).join('\n')))pages.push({copy,label:'Sources'});
  return pages;
}
function hudSourceLabel(value){return String(value||'').replace(/[\s\u0085]+/gu,' ').trim().slice(0,55);}
function hudDisplayState(){
  const contextBrief=briefHUDState();
  const base={status:liveIsActive()?liveController?.state==='listening'?'Listening':'Mic off':activeCapture()?'Capturing':'Preview',source:hudSourceLabel(hudStep?.snapshot.sourceTitle||contextBrief?.record.sourceTitle||contextBrief?.record.title||current.title),page:0,total:1,selectLabel:'Actions',selectDisabled:editing,previousDisabled:true,nextDisabled:true,undoAvailable:hudCanUndo()&&!hudIsWorking(),undoLabel:'Undo',detailsAvailable:false,detailsLabel:'Details',attention:''};
  if(hudFlow.notice)return {...base,kind:'notice',label:hudFlow.notice.label,copy:hudFlow.notice.copy,notice:true,selectLabel:'Continue',selectDisabled:false};
  if(hudIsWorking())return {...base,kind:'working',label:hudFlow.pending?'Saving':research.busy?'Looking it up':'Understanding',copy:research.busy?'Keep going. A sourced answer will appear here when it is ready.':'One moment. You can go back while Aster finishes.',selectLabel:'Please wait',selectDisabled:true};
  if(hudFlow.menu){
    const menu=hudFlow.menu,index=Math.max(0,Math.min(menu.index,menu.items.length-1));menu.index=index;
    return {...base,kind:'menu',label:menu.label||'Choose an action',copy:menu.copy||'',source:menu.kind==='steps'&&menu.scope==='all'?hudSourceLabel(menu.items[index]?.step?.sourceTitle||'All saved meetings'):base.source,choices:menu.items,selectedIndex:index,page:index,total:menu.items.length,selectLabel:menu.kind==='steps'&&menu.items[index]?.step?'Open next step':menu.kind==='questions'&&menu.items[index]?.memoryId?'Open question':menu.items[index]?.label||'Select',selectDisabled:editing||Boolean(menu.items[index]?.disabled),previousDisabled:index===0,nextDisabled:index===menu.items.length-1};
  }
  if(hudStep){
    const snapshot=hudStep.snapshot,fresh=nextStepIsCurrent(snapshot,memories);
    const pages=fresh?nextStepDisplayPages(snapshot):[{label:'Next step changed',text:'This step was edited, paused, completed elsewhere, or removed. Refresh the saved list before acting.'}];
    hudPage=Math.max(0,Math.min(hudPage,pages.length-1));
    return {...base,kind:'reading',label:pages[hudPage].label,copy:pages[hudPage].text,detail:pages[hudPage].detail||'',status:!fresh?'Refresh needed':snapshot.status==='done'?'Completed by you':'Next step open',page:hudPage,total:pages.length,previousDisabled:hudPage===0,nextDisabled:hudPage===pages.length-1,selectLabel:!fresh?'Choose on phone':hudPage===0?(snapshot.status==='done'?'Reopen next step':'Mark complete'):'Back to step',selectDisabled:editing||!fresh||!storageReady,detailsAvailable:fresh&&hudPage===0&&pages.some(page=>page.kind==='quote')};
  }
  const brief=briefHUDState();
  if(brief){hudPage=Math.max(0,Math.min(hudPage,brief.pages.length-1));const page=brief.pages[hudPage];return {...base,kind:'reading',attention:brief.run?.state==='complete'&&runIsCurrent(brief.run,currentMeetingForResearch(brief.run),memories,sessions)?'ready':'',label:page.label,copy:page.copy,status:brief.item.status==='resolved'?'Resolved by you':'Question open',source:hudSourceLabel(brief.record.sourceTitle||brief.record.title),page:hudPage,total:brief.pages.length,previousDisabled:hudPage===0,nextDisabled:hudPage===brief.pages.length-1};}
  const item=view==='research'?research.run:answer,show=hudAnswer&&item?.answer&&(view==='research'||item.sessionId===current.id);
  if(show){
    const pages=hudAnswerPages(item),complete=view!=='research'||item.state==='complete',fresh=view==='research'?runIsCurrent(item,current,memories,sessions):answerEvidenceCurrent(item);
    hudPage=Math.max(0,Math.min(hudPage,pages.length-1));
    return {...base,kind:'reading',attention:complete&&fresh?'ready':'',label:!complete?'Incomplete answer':!fresh?'Context changed':item.label?.startsWith('Scripted')?'Example answer':pages[hudPage].label==='Sources'?'Sources':view==='research'?`Research ${pages[hudPage].label.toLowerCase()}`:pages[hudPage].label,copy:pages[hudPage].copy,page:hudPage,total:pages.length,previousDisabled:hudPage===0,nextDisabled:hudPage===pages.length-1};
  }
  const descriptions=['Explain this conversation.','Look up a saved question.','Save this moment locally.','Your reviewed commitments.'];
  const choices=hudChoices.map(([label],index)=>({label,description:descriptions[index],disabled:editing||index===2&&(!storageReady||current.kind==='example')}));
  hudIndex=Math.max(0,Math.min(hudIndex,choices.length-1));
  return {...base,kind:'home',label:'What do you need?',choices,selectedIndex:hudIndex,page:hudIndex,total:choices.length,selectLabel:choices[hudIndex].label,selectDisabled:choices[hudIndex].disabled,previousDisabled:hudIndex===0,nextDisabled:hudIndex===choices.length-1};
}
function openHUDActions(){hudFlow.menu={kind:'actions',key:hudContextKey(),label:'Choose an action',index:0,items:hudActionChoices()};refreshHUD();}
function hudNotice(label,copy){hudFlow.menu=null;hudFlow.notice={label,copy};refreshHUD();}
function dismissHUDNotice(){const notice=hudFlow.notice;hudFlow.notice=null;if(notice?.action==='steps-list')hudNextSteps(notice.list);else refreshHUD();}
function hudBack(){
  if(hudFlow.notice){dismissHUDNotice();return;}
  if(hudFlow.menu){hudFlow.menu=hudFlow.menu.parent||null;refreshHUD();return;}
  if(hudStep&&hudPage>0){hudPage=0;refreshHUD();return;}
  if(hudStep){hudNextSteps(hudStep.list);return;}
  if(hudBrief||hudAnswer){hudBrief=null;hudAnswer=false;hudPage=0;refreshHUD();return;}
  if(previewOpen)closeDialog();
}
function hudResearchPreview(memoryId,itemId){
  prepareBriefResearch(memoryId,itemId);
  if(research.briefOrigin?.memoryId!==memoryId||research.briefOrigin.itemId!==itemId)return;
  research.useOriginContext=false;hudBrief={memoryId,itemId};hudAnswer=false;
  // A short character count can still be tall when it contains line breaks or
  // wide glyphs. Keep the full sharing review on the companion in those cases.
  const visualWidth=[...research.query].reduce((width,char)=>width+(/[MWmw@%#]|[^\u0020-\u024f]/u.test(char)?2:1),0);
  const compact=research.query.length<=140&&!/[\r\n\t\u0085\u2028\u2029]/u.test(research.query)&&visualWidth<=180;
  hudFlow.menu={kind:'research-preview',key:hudContextKey(),origin:research.briefOrigin,query:research.query,label:compact?'Question only · OpenAI':'Review on companion',copy:compact?research.query:'This question needs more space. Review its full text and sharing choices on the companion.',index:0,items:[...(compact?[{id:'confirm-research',label:'Search the web',description:'Send only this question. Internet required.'}]:[]),{id:'edit-query',label:'Edit on companion',description:'Change the question or sharing choices.'},{id:'read',label:'Back to question'}]};
  render();showPreview();
}
function hudHomeResearch(){
  const items=[];
  for(const record of memories.filter(value=>value.kind==='meeting-brief'&&value.brief?.reviewed&&value.enabled!==false))for(const item of record.brief.items||[]){
    if(item.kind!=='question'||item.status==='resolved'||item.include===false||item.reviewed!==true)continue;
    items.push({id:`question:${record.id}:${item.id}`,label:item.text.length>76?`${item.text.slice(0,73)}…`:item.text,description:String(record.sourceTitle||record.title).slice(0,60),memoryId:record.id,itemId:item.id});
    if(items.length>=8)break;
  }
  hudFlow.menu={kind:'questions',key:hudContextKey(),label:'Choose a question',index:0,items:[...items.slice(0,8),{id:'write-query',label:'Write a question',description:'Open the companion workspace.'},{id:'read',label:'Back'}]};refreshHUD();
}
function hudNextSteps({scope='meeting',status='open',offset=0,index=0}={}){
  scope=scope==='all'?'all':'meeting';status=status==='done'?'done':'open';
  const sessionId=scope==='meeting'?current.id:null;
  let window=nextStepWindow(memories,{sessionId,status,offset,limit:HUD_STEPS_PER_PAGE});
  if(!window.steps.length&&window.total&&offset>0)window=nextStepWindow(memories,{sessionId,status,offset:Math.floor((window.total-1)/HUD_STEPS_PER_PAGE)*HUD_STEPS_PER_PAGE,limit:HUD_STEPS_PER_PAGE});
  const short=text=>text.length>76?`${text.slice(0,73)}…`:text;
  const items=window.steps.map(step=>({id:`step:${step.memoryId}:${step.itemId}`,step,label:short(step.text),description:scope==='all'?short(step.sourceTitle):nextStepDisplayPages(step)[0]?.detail||short(step.sourceTitle)}));
  if(window.hasMore)items.push({id:'steps-more',label:'More steps',description:`Continue after ${window.offset+window.steps.length} of ${window.total}.`});
  if(window.hasPrevious)items.push({id:'steps-previous',label:'Previous steps',description:'Return to the earlier group.'});
  items.push({id:'steps-scope',label:scope==='meeting'?'All meetings':'This meeting'},{id:'steps-status',label:status==='open'?'Show completed':'Show open'},{id:'read',label:'Back'});
  hudStep=null;hudBrief=null;hudAnswer=false;hudPage=0;hudFlow.notice=null;
  hudFlow.menu={kind:'steps',scope,status,offset:window.offset,index:Math.max(0,Math.min(index,window.steps.length?window.steps.length-1:items.length-1)),total:window.total,key:hudContextKey(),label:`${status==='done'?'Completed':'Open'} next steps · ${scope==='all'?'All meetings':'This meeting'}`,copy:window.steps.length?`${window.offset+1}–${window.offset+window.steps.length} of ${window.total} saved ${window.total===1?'step':'steps'}`:`No ${status==='done'?'completed':'open'} next steps ${scope==='all'?'saved':'in this meeting'}.`,items};
  refreshHUD();
}
function showNextStepPreview(snapshot,list={scope:'meeting',status:'open',offset:0,index:0}){
  if(!nextStepIsCurrent(snapshot,memories)){hudNextSteps(list);hudFlow.menu.copy='The list changed. Choose a current saved step.';refreshHUD();return;}
  activateWearerSelection();hudStep={snapshot:structuredClone(snapshot),list:{scope:list.scope,status:list.status,offset:list.offset,index:list.index}};
  hudFlow.menu=null;hudFlow.notice=null;hudBrief=null;hudAnswer=false;hudPage=0;showPreview();
}
async function hudSelect(){
  if(hudIsWorking()||editing)return;
  if(hudFlow.notice){dismissHUDNotice();return;}
  const menu=hudFlow.menu;
  if(!menu){
    if(hudStep){if(hudPage===0)await completeHUDStep();else{hudPage=0;refreshHUD();}return;}
    if(briefHUDState()||hudDisplayState().kind==='reading'){openHUDActions();return;}
    if(hudIndex===3){hudNextSteps();return;}
    if(hudIndex===1){hudHomeResearch();return;}
    if(hudIndex===2){
      if(!storageReady||current.kind==='example')return;
      hudFlow.pending=true;refreshHUD();
      try{await markMoment();hudNotice('Moment marked',activeCapture()?`Saved at ${formatTime(captureElapsed())}. Keep going; revisit it later.`:'Your current context is marked locally for later.');}catch(error){hudNotice('Could not mark',String(error.message||'Try again.').slice(0,170));}finally{hudFlow.pending=false;refreshHUD();}return;
    }
    if(current.kind==='example'){await handleAction('quick-context',{dataset:{}});return;}
    hudFlow.menu={kind:'context-preview',key:hudContextKey(),label:'Understand this moment?',copy:'Send confirmed text from this meeting to OpenAI. Saved notes and preferences stay out.',index:0,items:[{id:'confirm-context',label:'Explain this moment',description:'Send the confirmed meeting text.'},{id:'read',label:'Cancel'}]};refreshHUD();return;
  }
  const choice=menu.items[menu.index];if(!choice||choice.disabled)return;
  if(menu.key!==hudContextKey()){hudNotice('Context changed','Nothing was sent or changed. Open Actions again using the current context.');return;}
  if(menu.kind==='actions'){
    const currentChoice=hudActionChoices().find(item=>item.id===choice.id);
    if(!currentChoice||currentChoice.disabled){hudNotice('Action unavailable','The answer or question changed. Return to reading and choose again.');return;}
  }
  if(choice.id==='read'){hudFlow.menu=null;refreshHUD();return;}
  if(choice.step){showNextStepPreview(choice.step,menu);return;}
  if(choice.id==='steps-more'||choice.id==='steps-previous'){hudNextSteps({...menu,offset:choice.id==='steps-more'?menu.offset+HUD_STEPS_PER_PAGE:Math.max(0,menu.offset-HUD_STEPS_PER_PAGE),index:0});return;}
  if(choice.id==='steps-scope'){hudNextSteps({scope:menu.scope==='all'?'meeting':'all',status:menu.status});return;}
  if(choice.id==='steps-status'){hudNextSteps({scope:menu.scope,status:menu.status==='open'?'done':'open'});return;}
  if(choice.id==='steps-list'){hudNextSteps(hudStep?.list);return;}
  if(choice.id==='step-source'){
    if(hudStep){const pages=nextStepDisplayPages(hudStep.snapshot);hudPage=Math.max(0,pages.findIndex(page=>page.kind==='quote'));hudFlow.menu=null;refreshHUD();}return;
  }
  if(choice.id==='complete-step'){await completeHUDStep();return;}
  if(choice.memoryId){hudFlow.menu=null;showBriefQuestionPreview(choice.memoryId,choice.itemId);return;}
  if(choice.id==='research'){
    const brief=briefHUDState();if(brief)hudResearchPreview(brief.record.id,brief.item.id);return;
  }
  if(choice.id==='resolve'){
    const brief=briefHUDState();if(!brief)return;
    const resolved=brief.item.status==='resolved';
    const navigation=wearerNavigation;hudFlow.pending=true;refreshHUD();
    try{const receipt=await storage.updateBriefQuestion(brief.record.id,brief.item.id,!resolved,{expectedRecord:brief.record,withUndo:true});
      if(receipt){hudLatestUndo=receipt;updateBriefMemory(receipt.after);if(navigation===wearerNavigation)hudNotice(resolved?'Question reopened':'Question resolved','Saved locally. Undo is available.');}
    }catch(error){if(navigation===wearerNavigation)hudNotice('Could not update',String(error.message||'Try again.').slice(0,170));}finally{hudFlow.pending=false;refreshHUD();}return;
  }
  if(choice.id==='cancel-confirm'){hudFlow.menu=menu.parent;refreshHUD();return;}
  if(choice.id==='confirm-resolve'){
    const brief=selectedBriefQuestion(menu.memoryId,menu.itemId);
    if(!brief||memoryState(brief.record,memories).status!=='enabled'||!storageReady||briefWorkspace.pendingIds.has(`${menu.memoryId}:${menu.itemId}`))return;
    hudFlow.pending=true;refreshHUD();
    try{await toggleReviewedQuestion(menu.memoryId,menu.itemId);hudNotice(menu.resolved?'Question reopened':'Question resolved','Saved locally by you. Select Continue to read, or Back to return.');}catch(error){hudNotice('Could not update',String(error.message||'Try again.').slice(0,170));}finally{hudFlow.pending=false;refreshHUD();}return;
  }
  if(choice.id==='save'||choice.id==='attach'){
    const navigation=wearerNavigation;hudFlow.pending=true;refreshHUD();
    try{
      if(choice.id==='attach'){const attached=await attachBriefResearch({withUndo:true});if(navigation===wearerNavigation)hudNotice(attached?'Answer attached':'Source unavailable',attached?'Saved with sources. The question stays open. Undo is available.':'The question or answer changed. Nothing was restored to this view.');}
      else{const item=view==='research'?research.run:answer;view==='research'?await saveResearch({withUndo:true}):await saveAnswer({withUndo:true});const saved=memories.some(memory=>memory.runId===item?.id||memory.answerId===item?.id);if(navigation===wearerNavigation)hudNotice(saved?'Answer saved':'Could not save',saved?'Kept locally with its evidence. Undo is available.':'The context changed. Read the current answer before saving.');}
    }catch(error){if(navigation===wearerNavigation)hudNotice('Could not save',String(error.message||'Try again.').slice(0,170));}finally{hudFlow.pending=false;refreshHUD();}return;
  }
  if(choice.id==='confirm-research'){
    if(!briefOriginIsCurrent(menu.origin,memories)||research.query!==menu.query||research.useOriginContext||research.useMemory||research.useContext){hudNotice('Sharing preview changed','Nothing was sent. Preview the question and sharing choices again.');return;}
    const previousSerial=research.serial;
    hudFlow.menu=null;hudBrief=null;const operation=launchResearch(),navigation=wearerNavigation;await operation;
    if(navigation!==wearerNavigation)return;
    if(research.serial!==previousSerial+1)return;
    if(research.run?.state!=='complete'){hudNotice('Research did not finish',String(research.run?.error?.message||research.run?.error||'No completed answer was returned. Try again when you are ready.').slice(0,170));return;}
    const brief=briefHUDState();hudPage=brief?Math.max(0,brief.pages.findIndex(page=>/answer/.test(page.label))):0;refreshHUD();return;
  }
  if(choice.id==='confirm-context'){hudFlow.menu=null;const operation=ask('What is this conversation about? What do I need to understand right now?','context',{memoryEvidence:[]}),navigation=wearerNavigation;await operation;if(navigation!==wearerNavigation)return;if(askError)hudNotice('Could not explain',askError.slice(0,170));refreshHUD();return;}
  if(choice.id==='return-point'){hudFlow.menu=null;returnToBriefQuestion();return;}
  if(choice.id==='edit-query'||choice.id==='write-query'){hudFlow.menu=null;hudBrief=null;closeDialog();if(choice.id==='write-query')await handleAction('research-meeting',{dataset:{}});else openResearch();document.querySelector('#research-question')?.focus();return;}
  if(choice.id==='open-answer'){
    const brief=briefHUDState(),id=brief?.run?.savedMemoryId||brief?.memory?.id;hudFlow.menu=null;hudBrief=null;closeDialog();if(id)openSavedResearch(id);else if(view==='research')openResearch();else render();
  }
}
function clipsHTML(){
  const list=activeSessionClips();
  if(!list.length)return '<p class="side-empty">Your recordings will appear here. Listen back, transcribe a moment, and carry the useful parts forward.</p>';
  return list.map((clip,i)=>`<article class="recording-item"><div class="recording-title">${icon('mic')}Moment ${i+1}<span>${clip.durationMs==null?'Recovered':formatTime(clip.durationMs)}</span></div><audio controls preload="none" src="${e(clipURL(clip))}" aria-label="Play recorded moment ${i+1}"></audio>${clip.status==='recovered'?'<p class="hint">Recovered after an interruption. Playback may be incomplete.</p>':''}${clip.status==='unsaved'?'<p class="hint">Not saved to this browser. Download now to keep it.</p>':''}<div class="form-actions"><a class="button small" href="${e(clipURL(clip))}" download="aster-moment-${i+1}.${clip.mimeType?.includes('mp4')?'m4a':clip.mimeType?.includes('ogg')?'ogg':'webm'}" title="Download recording">${icon('download')}${formatBytes(clip.blob.size)}</a>${button('transcribe',transcribing===clip.id?'Transcribing…':clip.transcribed?'Transcribed':'Transcribe','file','small',`data-id="${e(clip.id)}" ${disabled(Boolean(transcribing)||clip.transcribed||activeCapture()||editing)}`)}</div></article>`).join('')+`<p class="hint">Transcribe sends this audio to OpenAI. Notes and answers are saved only in this browser.</p>`;
}
function answerEvidenceCurrent(item){return Boolean(item&&isCurrentAnswer(item,current)&&memoryEvidenceIsCurrent(item.memoryEvidence||[],memories));}
function evidenceDependencies(evidence){return {relatedMemoryIds:[...new Set(evidence.flatMap(item=>[item.id,...(item.dependencyIds||[]),...(item.relatedMemoryIds||[])]))],relatedSessionIds:[...new Set(evidence.flatMap(item=>[item.sessionId,...(item.relatedSessionIds||[])]).filter(Boolean))]};}
function evidenceHTML(evidence=[],title='Saved information used'){
  if(!evidence.length)return '';
  return `<details class="personal-evidence"><summary>${icon('book')}${e(title)} · ${evidence.length} ${evidence.length===1?'item':'items'}</summary>${evidence.map(item=>`<article><div><strong>${e(item.title)}</strong><span>${e(memoryKind(item))}</span></div><p>${e(item.text)}</p><small>${e(item.origin||'Saved by you')}</small></article>`).join('')}</details>`;
}
function meetingMemorySelectionHTML(){
  const evidence=askUseMemory?selectMemoryEvidence(memories,question):[];
  return `<label class="meeting-memory-toggle"><input id="ask-use-memory" type="checkbox" ${askUseMemory?'checked':''} ${disabled(busy)}>Use saved notes and preferences</label><div id="meeting-memory-preview">${askUseMemory?evidenceHTML(evidence,'Will be shared with this question')||'<p class="hint">No matching enabled notes or preferences.</p>':'<p class="hint">Saved information stays out of this request unless selected.</p>'}</div>`;
}
function refreshMeetingMemoryPreview(){const node=document.querySelector('#meeting-memory-preview');if(node)node.innerHTML=askUseMemory?evidenceHTML(selectMemoryEvidence(memories,question),'Will be shared with this question')||'<p class="hint">No matching enabled notes or preferences.</p>':'<p class="hint">Saved information stays out of this request unless selected.</p>';}
function memoryStatusLabel(state){return ({enabled:'Available when selected',disabled:'Paused in answers',superseded:'Replaced · kept as history',invalid:'Original unavailable',historical:'Earlier evidence changed'})[state.status]||state.status;}
function memoryAnswerHTML(){
  const run=memoryAssistant.run;if(!run)return '';
  const finished=run.state==='complete',fresh=memoryEvidenceIsCurrent(run.memoryEvidence,memories),saved=memories.some(m=>m.answerId===run.id);
  return `<section class="answer memory-answer" aria-label="Saved-memory answer"><div class="answer-meta">${icon('book')}${finished?'Answer from selected saved information':run.state==='running'?'Reading selected saved information…':'Incomplete answer'}${run.firstTokenMs!=null?`<span class="response-timing">First text ${timingLabel(run.firstTokenMs)}</span>`:''}</div><h3>${e(run.question)}</h3>${!fresh?'<p class="stale">A source changed or was replaced. This keeps the earlier snapshot; ask again before saving.</p>':''}<div class="answer-body">${formatAnswerHTML(displayStreamText(run.answer))}</div>${run.error?`<p class="error-inline" role="alert">${e(run.error)}</p>`:''}${evidenceHTML(run.memoryEvidence)}<div class="answer-actions">${run.state==='running'?button('cancel-memory-ask','Stop answer','stop','small'):button('repeat-memory-ask','Ask again','arrow','small')}${finished?button('save-memory-answer',saved?'Saved to memory':'Remember this',saved?'check':'bookmark','small',disabled(saved||!fresh||!storageReady)):''}</div></section>`;
}
function memoryAssistantHTML(){
  const preview=selectMemoryEvidence(memories,memoryAssistant.query);
  return `<section class="card memory-assistant" aria-label="Ask saved memory"><div class="assistant-heading">${icon('star')}Bring back something you kept.</div><p class="assistant-sub">Ask your saved notes. This request includes the preview below and no meeting context.</p><form id="memory-ask-form"><textarea id="memory-question" aria-label="Ask saved memory" maxlength="2000" placeholder="What budget did I save for this project?" ${disabled(memoryAssistant.busy)}>${e(memoryAssistant.query)}</textarea><div class="memory-ask-footer"><span>Sending shares these items with OpenAI.</span><button class="button primary small" type="submit" ${disabled(memoryAssistant.busy)}>${icon('arrow')}Ask saved memory</button></div></form><div id="memory-query-preview">${evidenceHTML(preview,'Will be shared')||'<p class="hint">No matching enabled notes. Try a word from a saved title.</p>'}</div><div id="memory-answer-output">${memoryAnswerHTML()}</div></section>`;
}
async function askMemory(){
  if(memoryAssistant.busy)return;
  const query=memoryAssistant.query.trim();if(!query){toast('Add a question about something saved.');return;}
  if(!status.configured){showSettings();return;}
  const evidence=selectMemoryEvidence(memories,query);
  if(!evidence.length){toast('No relevant enabled notes were found. Try a more specific saved title.');return;}
  const serial=++memoryAssistant.serial;memoryAssistant.controller=new AbortController();memoryAssistant.busy=true;
  memoryAssistant.run={id:crypto.randomUUID(),question:query,memoryEvidence:evidence,...evidenceDependencies(evidence),answer:'',state:'running',error:'',createdAt:new Date().toISOString()};render();
  try{
    let final=null;
    await streamAnswer({question:query,context:'',mode:'context',speed:'quick',memories:personalMemoryToProvider(evidence),preference:preferences.detail==='detailed'?'Give useful detail.':'Be concise. Give the useful answer first.'},{token:status.token,fetchImpl:authorizedFetch,signal:memoryAssistant.controller.signal,onEvent:event=>{
      if(serial!==memoryAssistant.serial)return;
      if(event.type==='delta'){memoryAssistant.run.answer+=event.text||'';const output=document.querySelector('#memory-answer-output');if(output)output.innerHTML=memoryAnswerHTML();}
      if(event.type==='done')final=event;
      if(event.type==='error')throw new Error(event.error?.message||'The answer did not finish.');
    }});
    if(serial!==memoryAssistant.serial)return;
    if(!final?.answer?.trim())throw new Error('The answer did not finish.');
    memoryAssistant.run={...memoryAssistant.run,...final,state:'complete'};
  }catch(error){if(serial===memoryAssistant.serial&&error.name!=='AbortError')memoryAssistant.run={...memoryAssistant.run,state:'error',error:error.message};}
  finally{if(serial===memoryAssistant.serial){memoryAssistant.busy=false;memoryAssistant.controller=null;if(view==='memory')render();}}
}
function cancelMemoryAsk(){memoryAssistant.serial++;memoryAssistant.controller?.abort();memoryAssistant.controller=null;memoryAssistant.busy=false;if(memoryAssistant.run)memoryAssistant.run={...memoryAssistant.run,state:'cancelled',error:'Stopped. This incomplete answer was not saved.'};}
async function saveMemoryAnswer(){
  const run=memoryAssistant.run;if(savingMemoryAssistant||!storageReady||run?.state!=='complete')return;
  if(!memoryEvidenceIsCurrent(run.memoryEvidence,memories)){toast('A source changed. Ask again before saving.');return;}
  if(memories.some(m=>m.answerId===run.id))return;
  savingMemoryAssistant=true;
  try{
    const item={id:crypto.randomUUID(),kind:'answer',memoryType:'note',enabled:true,answerId:run.id,title:run.question,text:run.answer,label:'AI answer · selected saved information',sourceTitle:'Saved memory',sourceSnapshot:run.memoryEvidence.map(m=>`${m.title} (${m.kind||memoryKind(m)}):\n${m.text}`).join('\n\n'),memoryEvidence:run.memoryEvidence,...evidenceDependencies(run.memoryEvidence),createdAt:new Date().toISOString()};
    await storage.saveMemoryResult(item);memories.unshift(item);render();toast('Answer saved with the exact information it used.');
  }finally{savingMemoryAssistant=false;}
}
function clearRemovedEvidence(removed){
  if(hudStep&&removed.includes(hudStep.snapshot.memoryId)){hudStep=null;hudFlow.menu=null;hudFlow.notice=null;}
  if(removed.includes(briefWorkspace.savedId))resetBriefDraft();
  if(hudBrief&&(removed.includes(hudBrief.memoryId)||removed.includes(hudBrief.researchId)))hudBrief=null;
  const uses=item=>Boolean(item&&(removed.includes(item.savedMemoryId)||removed.includes(item.answerId)||item.relatedMemoryIds?.some(id=>removed.includes(id))||(item.memoryEvidence||item.memories||[]).some(m=>removed.includes(m.id))));
  if(uses(answer)||uses(liveDraft))resetQuestion();
  if(uses(memoryAssistant.run)){cancelMemoryAsk();memoryAssistant.run=null;}
  if(uses(research.run)||uses(research.followup)||removed.includes(research.briefOrigin?.memoryId))clearResearch();
  answerCache.entries.clear();
}
async function refreshMemoriesAfterDelete(removed){
  memories=memories.filter(memory=>!removed.includes(memory.id)).map(memory=>memory.kind==='meeting-brief'?pruneBriefResearchLinks(memory,removed):memory);
  if(storage.all)try{memories=await storage.all('memories');}catch{/* The committed deletion and mirrored link pruning remain visible. */}
}
function personalMemoryChanged(){answerCache.entries.clear();refreshMeetingMemoryPreview();}
async function toggleMemoryEnabled(id){
  if([...briefWorkspace.pendingIds].some(key=>key.startsWith(`${id}:`))){toast('Wait for this brief’s current update to finish before pausing its memory.');return;}
  const original=memories.find(m=>m.id===id);if(!original)return;
  const updated={...structuredClone(original),enabled:original.enabled===false,memoryVersion:(Number.isSafeInteger(original.memoryVersion)?original.memoryVersion:0)+1,updatedAt:new Date().toISOString()};
  await storage.put('memories',updated);memories=memories.map(m=>m.id===id?updated:m);personalMemoryChanged();render();toast(updated.enabled?'Memory available when you select it.':'Memory paused in answers.');
}
async function askWithLatestSpeech(){
  if(busy||editing||liveController?.state!=='listening')return;
  const query=question.trim();if(!query){toast('Write a question first.');return;}
  const sessionId=current.id,generation=liveGeneration,controller=liveController,mode=askMode,useMemory=askUseMemory;
  const selected=useMemory?selectMemoryEvidence(memories,query):[];
  const serial=++requestSerial;busy=true;abortController=new AbortController();meetingStage='Confirming the latest captured speech…';liveDraft=null;answer=null;hudAnswer=false;render();
  try{
    await controller.flush({signal:abortController.signal});
    if(serial!==requestSerial||generation!==liveGeneration||current.id!==sessionId||controller!==liveController)return;
    if(!memoryEvidenceIsCurrent(selected,memories))throw new Error('A selected memory changed while speech was transcribing. Review it and ask again.');
    busy=false;abortController=null;await ask(query,mode,{memoryEvidence:selected,useMemory});
  }catch(error){if(serial===requestSerial&&error.name!=='AbortError')askError=`Could not include the latest speech: ${error.message}`;}
  finally{if(serial===requestSerial){busy=false;abortController=null;render();}}
}

function memoryHTML(){
  const results=rankMemories(memories,search).filter(item=>{
    const state=memoryState(item,memories);
    return memoryFilter==='all'||memoryFilter==='history'&&state.status!=='enabled'||memoryFilter==='preferences'&&state.kind==='preference'||memoryFilter==='corrections'&&state.kind==='correction';
  });
  return `<div class="page-intro"><div><div class="overline">Built from what you choose to keep</div><h1>A memory you can see.</h1><p>Keep the useful parts. Correct them as your world changes.</p></div>${button('new-memory','Add a memory','plus','',disabled(!storageReady))}</div>${memoryAssistantHTML()}<div class="memory-top"><label class="search-field">${icon('search')}<input id="memory-search" value="${e(search)}" placeholder="Find something you saved…" aria-label="Search saved memory"></label>${button('export','Export memory','download','',disabled(!memories.length))}</div><div class="memory-filters" role="group" aria-label="Memory filter">${[['all','All memory'],['preferences','Preferences'],['corrections','Corrections'],['history','History & paused']].map(([value,label])=>`<button data-action="memory-filter" data-filter="${value}" aria-pressed="${memoryFilter===value}">${label}</button>`).join('')}</div><div class="count-note">${results.length} ${results.length===1?'memory':'memories'}${search?' found · keyword search':' · saved by you'}</div><div class="memory-grid">${results.length?results.map(memory=>{
    const state=memoryState(memory,memories),target=memories.find(m=>m.id===memory.replacesId);
    return `<article class="card memory-card ${state.status!=='enabled'?'memory-historical':''}"><div class="memory-meta"><span class="memory-type ${e(state.kind)}">${e(state.kind)}</span><span>${dateLabel(memory.createdAt)}</span></div><h2>${e(memory.title)}</h2><div class="memory-state">${e(memoryStatusLabel(state))}</div>${memory.replacesId?`<p class="memory-link">Correction to: ${e(target?.title||'Original unavailable · edit to relink')}</p>`:''}${state.conflict?'<p class="memory-conflict">More than one enabled correction targets this note. Review both; answers may report the conflict.</p>':''}<div class="memory-body">${formatAnswerHTML(memory.text)}</div><div class="answer-sources">${sourcesHTML(memory.sources)}</div>${memory.sourceTitle?`<div class="memory-provenance">From ${e(memory.sourceTitle)}</div>`:''}<div class="answer-actions"><div>${button('toggle-memory',memory.enabled===false?'Enable':'Pause','','small',`data-id="${e(memory.id)}" ${disabled(state.status==='invalid'||!storageReady)}`)}${memory.sourceSnapshot?button('memory-source','View context','file','small',`data-id="${e(memory.id)}"`):''}</div><div><button class="icon-button" data-action="edit-memory" data-id="${e(memory.id)}" aria-label="Edit ${e(memory.title)}" title="Edit memory">${icon('edit')}</button><button class="icon-button" data-action="delete-memory" data-id="${e(memory.id)}" aria-label="Delete ${e(memory.title)}" title="Delete memory">${icon('trash')}</button></div></div></article>`;
  }).join(''):`<div class="card memory-empty">${icon('book')}<h2>${search||memoryFilter!=='all'?'Nothing here matches yet.':'Let your assistant grow with you.'}</h2><p>${search||memoryFilter!=='all'?'Try a different word or filter.':'Save a note, an explicit preference, or a correction. You decide what stays.'}</p>${!search?button('new-memory','Save a memory','plus','primary',disabled(!storageReady)):''}</div>`}</div>`;
}
function researchHTML(){
  const evidence=researchMemoryPreview();
  const saved=memories.filter(m=>m.kind==='research').slice(0,6);
  return `<div class="page-intro research-intro"><div><div class="overline">A question can take you somewhere</div><h1>Get a little further.</h1><p>Look it up. Work it out. Bring it back to your world.</p></div><div class="research-speed-note">${icon('clock')}First words appear as they arrive</div></div>
    <div class="main-grid research-grid"><div class="main-column"><section class="card research-composer" aria-label="Research question"><div class="research-card-heading"><span class="overline">What are you curious about?</span><div class="speed-toggle" role="group" aria-label="Research depth"><button data-action="speed-quick" aria-pressed="${research.speed==='quick'}" ${disabled(research.busy)}>Quick</button><button data-action="speed-thorough" aria-pressed="${research.speed==='thorough'}" ${disabled(research.busy)}>Thorough</button></div></div>
    <form id="research-form"><textarea id="research-question" aria-label="Research question" maxlength="2000" placeholder="Find a fact, compare an idea, or check a claim…" ${disabled(research.busy)}>${e(research.query)}</textarea><div class="research-form-bottom"><span>${research.speed==='quick'?'A brief answer, with useful sources.':'More detail, comparisons, and caveats.'}</span><button class="button primary" type="submit" ${disabled(research.busy)}>${icon('globe')}Research ${icon('arrow')}</button></div></form>
    ${research.followup?`<div class="followup-context">${icon('back')}Following “${e(research.followup.question.slice(0,80))}”<button data-action="clear-followup" aria-label="Clear follow-up context" ${disabled(research.busy)}>${icon('close')}</button></div>`:''}
    ${briefResearchComposerHTML({origin:research.briefOrigin,includeQuote:research.useOriginContext,current:!research.briefOrigin||briefOriginIsCurrent(research.briefOrigin,memories),busy:research.busy||briefWorkspace.attaching})}
    <div class="research-context">${research.briefOrigin?'':`<label><input id="research-context" type="checkbox" ${research.useContext?'checked':''} ${disabled(research.busy)}>Use current meeting</label>`}<label><input id="research-memory" type="checkbox" ${research.useMemory?'checked':''} ${disabled(research.busy)}>Use relevant memory</label></div>
    <div class="research-disclosure" id="research-evidence-note">${researchEvidenceNote(evidence)}</div></section>
    ${!research.run&&!research.briefOrigin?`<div class="research-starters"><button data-action="research-prompt" data-prompt="Explain retrieval-augmented generation and link the original paper.">${icon('search')}Understand a concept ${icon('arrow')}</button><button data-action="research-prompt" data-prompt="What are the current options for running an AI assistant offline on a phone? Use official sources.">${icon('globe')}Explore the options ${icon('arrow')}</button><button data-action="research-prompt" data-prompt="What evidence supports this claim? Compare primary sources and state what is still uncertain.">${icon('shield')}Check a claim ${icon('arrow')}</button></div>`:''}
    <div id="research-output">${researchOutputHTML()}</div>
    ${saved.length?`<section class="saved-research"><div class="section-inline"><h2>Keep following the thread.</h2><span>Saved research</span></div>${saved.map(m=>`<button class="saved-research-row" data-action="open-research" data-id="${e(m.id)}">${icon('bookmark')}<span>${e(m.title)}<small>${dateLabel(m.createdAt)} · ${(m.sources||[]).length} ${(m.sources||[]).length===1?'source':'sources'}</small></span>${icon('arrow')}</button>`).join('')}</section>`:''}</div>
    <aside class="right-column"><div class="device-label"><span>${icon('glasses')}Your glasses, at a glance</span><button class="icon-button" data-action="preview" aria-label="Open display preview">${icon('expand')}</button></div><div class="device-wrap"><div id="device-preview">${deviceHTML()}</div>${bandHTML()}<p class="device-help"><strong>Display & band preview.</strong> A brief answer stays readable at a glance. Hardware is not connected.</p></div><section class="tool-shelf" aria-label="Available tools"><div class="side-section-head"><h3>A few useful tools.</h3><span>Ready when needed</span></div>${TOOL_CATALOG.map(tool=>`<button class="tool-row" data-action="${tool.action}"><span class="tool-icon">${icon(tool.icon)}</span><span><strong>${tool.title}</strong><small>${tool.description}</small></span><span class="tool-tag">${toolAvailable(tool,status)?tool.local?'Local':'Connected':'Set up'}</span></button>`).join('')}</section></aside></div>`;
}
function researchEvidenceNote(evidence=researchMemoryPreview()){
  const details=[research.briefOrigin?research.useOriginContext?`Selected point and quote: ${research.briefOrigin.sourceTitle}`:'No meeting quote shared':research.useContext?`Meeting: ${current.title}${current.kind==='example'?' (fictional example)':''}`:'No meeting context',research.useMemory?`${evidence.length} selected saved ${evidence.length===1?'item':'items'}`:'No saved notes'];
  if(research.followup)details.push('Earlier research included for this follow-up');
  return `${e(details.join(' · '))}. Research sends the question and selected context to OpenAI and may search the web.${evidenceHTML(evidence,'Will be shared')}`;
}
function researchOutputHTML(){
  const run=research.run;if(!run)return '';
  const finished=run.state==='complete',currentEvidence=runIsCurrent(run,current,memories,sessions),saved=run.savedMemoryId||memories.some(m=>m.runId===run.id);
  const tools=[...new Set([...(run.toolsUsed||[]),...(run.memories?.length?['memory_search']:[]),...(run.context?['meeting_context']:[])])];
  return `<section class="card research-result ${!finished?'stream-draft':''}" aria-label="Research result"><div class="research-result-meta"><span>${icon(finished?'check':'spark')}${run.savedMemoryId?`Saved research · ${dateLabel(run.createdAt)}`:finished?'Research complete':run.state==='running'?e(run.message||'Researching…'):'Incomplete research'}</span><span class="research-elapsed" data-research-clock>${run.state==='running'?timingLabel(performance.now()-research.startedAt):timingLabel(run.elapsedMs)}</span></div><h2>${e(run.question)}</h2>
    ${!currentEvidence?'<div class="stale">The original point, included notes, or meeting have changed. This answer keeps the earlier evidence and cannot be newly attached or saved.</div>':''}
    ${run.state==='running'&&!run.answer?'<div class="research-pending"><span></span><span></span><span></span><p>Following the question…</p></div>':''}
    <div class="research-answer">${formatAnswerHTML(displayStreamText(run.answer))}</div>
    ${run.error?`<div class="error-inline" role="alert">${e(run.error)} Any text above is incomplete.</div>`:''}
    ${run.state==='cancelled'?'<p class="hint">Stopped. This partial answer was not saved.</p>':''}
    ${finished&&run.sources?.length?`<div class="research-sources"><div class="overline">Follow the evidence</div>${run.sources.map((source,i)=>{const url=safeURL(source.url);if(!url)return '';return `<a class="research-source" href="${e(url)}" target="_blank" rel="noopener noreferrer"><span class="source-number">${i+1}</span><span>${e(source.title||new URL(url).hostname)}<small>${e(new URL(url).hostname.replace(/^www\./,''))}</small></span>${icon('external')}</a>`;}).join('')}</div>`:''}
    ${finished&&!run.sources?.length?'<p class="hint research-source-note">No web citations were returned. Treat factual claims as unverified.</p>':''}
    ${evidenceHTML(run.memoryEvidence||run.memories,'Saved information used')}
    ${tools.length?`<div class="research-tool-use">${tools.map(id=>`<span>${icon(TOOL_CATALOG.find(t=>t.id===id)?.icon||'spark')}${e(toolLabel(id))}</span>`).join('')}</div>`:''}
    ${finished&&run.firstTokenMs!=null?`<p class="research-performance">First text in ${timingLabel(run.firstTokenMs)} · ${e(run.speed)} mode · ${e(run.model||'saved result')}</p>`:''}
    <div class="research-result-actions">${run.state==='running'?button('cancel-research','Stop research','stop','small'):`<div>${button('retry-research','Ask again','arrow','small')}${run.context||run.memories?.length?button('research-source','View context','file','small'):''}</div>`}${finished?button('save-research',saved?'Saved to memory':'Keep this research',saved?'check':'bookmark','primary small',disabled(saved||!currentEvidence||!storageReady)):''}</div>
    ${briefResearchResultHTML({run,attached:researchIsAttached(run),canAttach:canAttachBriefResearch(run),attaching:briefWorkspace.attaching})}
    ${finished?`<button class="research-followup" data-action="research-followup" ${disabled(!currentEvidence||briefWorkspace.attaching)}>Ask a follow-up ${icon('arrow')}</button>`:''}</section>`;
}
function scheduleStreamPaint(){if(streamPaintTimer)return;streamPaintTimer=setTimeout(()=>{streamPaintTimer=null;if(view==='research'){const node=document.querySelector('#research-output');if(node)node.innerHTML=researchOutputHTML();refreshHUD();}else if(view==='meeting'){const panel=document.querySelector('.assistant-panel');if(panel){const node=panel.querySelector('.answer');if(node)node.outerHTML=answerHTML();else panel.insertAdjacentHTML('beforeend',answerHTML());}const stage=document.querySelector('#meeting-stage');if(stage)stage.textContent=meetingStage;}},80);}
async function launchResearch(options={}){
  const query=research.query.trim();if(research.busy||briefWorkspace.attaching)return;if(!query){toast('Add a research question first.');return;}
  if(!status.configured){showSettings();return;}
  let snapshot;try{snapshot=researchSnapshot(query,current,memories,{...research,...options});}catch(error){toast(error.message);return;}
  if(!runIsCurrent(snapshot,current,memories,sessions)){toast('The selected memory or earlier meeting changed. Review it and ask again.');return;}
  activateWearerSelection();
  research.run=initialRun(snapshot);research.busy=true;research.startedAt=performance.now();research.controller=new AbortController();const navigation=wearerNavigation,serial=++research.serial;hudAnswer=false;hudBrief=null;hudStep=null;hudPage=0;render();
  try{
    await streamAnswer({question:query,context:snapshot.context,mode:'research',speed:snapshot.speed,memories:personalMemoryToProvider(snapshot.memories),preference:preferences.detail==='detailed'?'Explain with useful detail.':'Give the useful answer first. Keep it concise.'},{token:status.token,fetchImpl:authorizedFetch,signal:research.controller.signal,onEvent:event=>{
      if(serial!==research.serial)return;research.run=applyResearchEvent(research.run,event);if(navigation===wearerNavigation&&((event.type==='delta'&&event.text)||(event.type==='done'&&event.answer)))hudAnswer=true;scheduleStreamPaint();
    }});
  }catch(error){if(serial===research.serial&&error.name!=='AbortError')research.run={...research.run,state:'error',error:error.message};}
  finally{if(serial===research.serial){research.busy=false;research.controller=null;if(view==='research')render();}}
}
async function saveResearch({withUndo=false}={}){
  if(savingResearch||briefWorkspace.attaching||!storageReady||research.run?.state!=='complete')return;
  if(research.run.savedMemoryId||memories.some(m=>m.runId===research.run.id)){toast('This result is already saved.');return;}
  savingResearch=true;
  try{const run=research.run;if(!runIsCurrent(run,current,memories,sessions)){toast('The selected context changed. Ask again before saving.');return;}const memory=researchToMemory(run),result=await storage.saveMemoryResult(memory,{withUndo});if(withUndo)hudLatestUndo=result;memories.unshift(memory);if(research.run?.id===run.id)research.run.savedMemoryId=memory.id;render();toast('Research saved with its sources and original context.');}finally{savingResearch=false;}
}
function openResearch(){if(editing){toast('Save or cancel your notes before opening research.');return;}hudStep=null;hudFlow.menu=null;hudFlow.notice=null;view='research';hudAnswer=Boolean(research.run?.answer);render();}
function clearResearch(){research.serial++;research.controller?.abort();research.controller=null;research.busy=false;research.run=null;research.followup=null;research.query='';research.briefOrigin=null;research.useOriginContext=true;hudAnswer=false;hudBrief=null;hudStep=null;hudFlow.menu=null;hudFlow.notice=null;}
function openCalculator(){openDialog('A useful little calculation.',`<p class="dialog-copy">Arithmetic, percentages, and powers. This tool works locally without an AI request.</p><form id="calculator-form"><label class="field"><span>Expression</span><input name="expression" required maxlength="200" placeholder="15% * 240" autocomplete="off"></label><div class="form-actions"><button class="button primary" type="submit">Calculate ${icon('arrow')}</button></div></form><div id="calculator-result" aria-live="polite"></div><p class="hint">Use + − * /, parentheses, and ^ for powers. Write 15% * 240 for 15 percent of 240.</p>`);dialog.querySelector('input')?.focus();}
function focusHUD(){const surface=previewOpen?dialog:root;const next=surface.querySelector('[data-action="hud-select"]:not(:disabled)')||surface.querySelector('.band-controls button:not(:disabled)')||surface.querySelector('.dialog-head button');next?.focus({preventScroll:true});}
function refreshHUD(){const focused=Boolean(document.activeElement?.closest('.device,.band-controls'));const node=document.querySelector('#device-preview');if(node)node.innerHTML=deviceHTML();const controls=root.querySelector('.band-controls');if(controls)controls.outerHTML=bandHTML();if(previewOpen)renderPreview();if(focused||previewOpen)focusHUD();pairingClient?.publishSoon();}
function updateTimer(){document.querySelectorAll('[data-live-clock]').forEach(node=>node.textContent=formatTime(captureElapsed()));document.querySelectorAll('[data-clock]').forEach(node=>node.textContent=formatTime(captureElapsed()));if(research.busy)document.querySelectorAll('[data-research-clock]').forEach(node=>node.textContent=timingLabel(performance.now()-research.startedAt));}
function companionFocusReference(node){
  if(!node||!root.contains?.(node))return null;
  return {id:node.id||'',dataset:{...node.dataset}};
}
function focusCompanion(preferred=null){
  if(dialog.open)return false;
  const usable=node=>Boolean(node&&!node.disabled&&!node.hidden&&node.isConnected!==false&&!node.closest?.('[hidden]'));
  const targets=Array.from(root.querySelectorAll?.('button,input,textarea,select,a[href]')||[]);
  const restored=preferred&&targets.find(node=>usable(node)&&(preferred.id?node.id===preferred.id:
    preferred.dataset?.action&&Object.entries(preferred.dataset).every(([key,value])=>node.dataset?.[key]===value)));
  const next=view==='follow-through'?briefWorkspace.draft&&!briefWorkspace.savedId?'save-reviewed-brief':'preview-brief-action':view==='memory'?'new-memory':view==='research'?'save-research':answer?'save-answer':'quick-context';
  const candidates=[restored,root.querySelector(`[data-action="${next}"]:not(:disabled)`),root.querySelector('#research-form button:not(:disabled)'),root.querySelector('[data-action="workspace"]'),...targets];
  const target=candidates.find(usable);if(!target)return false;target.focus({preventScroll:true});return true;
}
function resetDialogState(){dialog.className='';previewOpen=false;settingsOpen=false;pairingOpen=false;}
function closeDialog(){dialog.close();resetDialogState();focusCompanion(dialogReturnFocus);}
function openDialog(title,html){if(!dialog.open)dialogReturnFocus=companionFocusReference(document.activeElement);resetDialogState();dialog.innerHTML=`<div class="dialog-head"><h2>${title}</h2><button class="icon-button" data-action="close-dialog" aria-label="Close">${icon('close')}</button></div>${html}`;if(!dialog.open)dialog.showModal();(dialog.querySelector('input:not(:disabled),textarea:not(:disabled),select:not(:disabled)')||dialog.querySelector('button:not(:disabled)'))?.focus({preventScroll:true});}
function renderPreview(){dialog.className='display-dialog';dialog.innerHTML=`<div class="dialog-head"><h2>Meta Ray-Ban Display · Browser simulation</h2><button class="icon-button" data-action="close-dialog" aria-label="Close preview">${icon('close')}</button></div>${deviceHTML()}${bandHTML()}<p class="device-help">Arrows move focus · Enter pinches the focused button. Hardware input is not connected.</p>`;}
function showPreview(){if(remoteHUDOperations){refreshHUD();return;}if(!dialog.open)dialogReturnFocus=companionFocusReference(document.activeElement);activateWearerSelection();previewOpen=true;settingsOpen=false;pairingOpen=false;renderPreview();if(!dialog.open)dialog.showModal();focusHUD();}
function pairedDisplaySnapshot(){
  const state=hudDisplayState(),result={};
  if(wearerDismissed||state.kind==='home'||state.kind==='menu'&&['steps','questions'].includes(hudFlow.menu?.kind)){
    wearerPanelKey='';
    return {kind:'idle',label:'Ready',title:'Choose on your phone',copy:'',source:'',page:0,total:1,choices:[],selectDisabled:true,previousDisabled:true,nextDisabled:true,panelOpen:false,detailsAvailable:false,undoAvailable:hudCanUndo()&&!hudIsWorking(),undoLabel:'Undo'};
  }
  const key=hudStep?`step:${hudStep.snapshot.memoryId}:${hudStep.snapshot.itemId}`:hudBrief?`brief:${hudBrief.memoryId}:${hudBrief.itemId}`:hudAnswer?`answer:${(view==='research'?research.run:answer)?.id||''}`:hudFlow.menu?`menu:${hudFlow.menu.kind}`:hudFlow.notice?'notice':'';
  if(key&&key!==wearerPanelKey){wearerPanelKey=key;wearerPanelId=crypto.randomUUID();}
  result.panelOpen=Boolean(key);if(key)result.panelId=wearerPanelId;
  for(const key of ['kind','label','title','copy','detail','status','source','selectLabel','detailsLabel','undoLabel','attention'])if(typeof state[key]==='string')result[key]=state[key];
  for(const key of ['page','total','selectedIndex'])if(Number.isSafeInteger(state[key]))result[key]=state[key];
  for(const key of ['selectDisabled','previousDisabled','nextDisabled','notice','detailsAvailable','undoAvailable'])result[key]=Boolean(state[key]);
  result.choices=Array.isArray(state.choices)?state.choices.map(item=>({label:String(item.label||''),description:String(item.description||''),disabled:Boolean(item.disabled)})):[];
  return result;
}
async function pairedHUDCommand(command){
  const state=pairedDisplaySnapshot();
  if(command!=='back'&&(editing||command==='select'&&state.selectDisabled||command==='up'&&state.previousDisabled||command==='down'&&state.nextDisabled||command==='undo'&&!state.undoAvailable||command==='details'&&!state.detailsAvailable))return false;
  remoteHUDOperations++;
  if(command==='select'||command==='undo'){
    // Acknowledge the input after it starts; long tool work keeps its own busy
    // guard and publishes progress, allowing a later Back without repeating it.
    const operation=Promise.resolve().then(()=>command==='undo'?hudUndo():hudSelect());
    operation.catch(failure).finally(()=>{remoteHUDOperations--;pairingClient?.publishSoon();});
    await Promise.resolve();return 'applied';
  }
  try{if(command==='up')await hudMove(-1);else if(command==='down')await hudMove(1);else if(command==='details')hudDetails();else if(command==='back'){
    wearerDismissed=true;wearerNavigation++;hudStep=null;hudBrief=null;hudAnswer=false;hudPage=0;hudFlow.menu=null;hudFlow.notice=null;wearerPanelKey='';refreshHUD();
  }else return false;return 'applied';}
  finally{remoteHUDOperations--;}
}
function pairingStatusText(){
  if(pairingError)return pairingError;
  if(pairingBusy)return 'Connecting…';
  if(pairingState.error)return pairingState.error;
  return pairingState.active?pairingState.connection==='waiting'?'Waiting for approval on your glasses.':'Phone link active. Your paired glasses can use Aster directly.':'Ready to authenticate your glasses. No account needed.';
}
function updatePairingStatus(){const node=dialog.querySelector('#pair-connection-status');if(node)node.textContent=pairingStatusText();}
function showPairing(){
  if(status.authorizationRequired&&!status.authorized){showSettings();return;}
  if(!storageReady){toast(storageError||'Open the connection from your editable workspace.');return;}
  openDialog('Aster, within reach.',`<p class="dialog-copy">Enter the six-digit code shown on your glasses, then pinch Approve there. This unlocks Ask Aster, Research and Saved directly on the glasses.</p><a class="button soft" href="/glasses" target="_blank" rel="noopener">Open wearer view ${icon('arrow')}</a><form id="pairing-form"><label class="field"><span>Code shown in the wearer view</span><input class="pairing-code-input" name="code" aria-label="Pairing code" inputmode="numeric" pattern="[0-9]{6}" maxlength="6" minlength="6" autocomplete="off" placeholder="000000" required></label><button class="button primary" type="submit" ${disabled(pairingBusy)}>Connect ${icon('glasses')}</button></form><p id="pair-connection-status" class="pairing-status" role="status">${e(pairingStatusText())}</p><p class="hint">After approval, you can close this page and use Aster on your glasses. Questions are sent to AI only when you ask; saving is your choice. Glasses notes are stored privately in this workspace. Existing phone notes and recordings stay in this browser. Keep this page open only for the optional Companion view.</p><div class="form-actions">${button('pairing-resume','Resume companion link','arrow','small',disabled(pairingBusy))}${button('pairing-revoke','Disconnect paired views','','small',disabled(!pairingState.active||pairingBusy))}</div><p class="hint pairing-local-note">${status.authorizationRequired?'Use this HTTPS wearer address on your glasses. Physical band input and readability still need device testing.':'Local browser testing on this computer. Physical glasses need a hosted HTTPS address; hardware input has not been verified.'}</p>`);
  pairingOpen=true;dialog.querySelector('input')?.focus();
}
async function claimPairedView(code){
  if(status.authorizationRequired&&!status.authorized){showSettings();return;}
  if(!pairingClient||pairingBusy||!storageReady)return;
  pairingBusy=true;pairingError='';updatePairingStatus();let connected=false;
  try{await pairingClient.claim(code,{assistant:true});try{localStorage.setItem('aster-companion-enabled-v1','yes');}catch{}pairingError='';connected=true;toast('Code accepted. Pinch Approve on your glasses to open Aster.');}
  catch(error){pairingError=error.message||'That code could not connect. Check the wearer view and try again.';}
  finally{pairingBusy=false;if(pairingOpen&&connected)showPairing();else updatePairingStatus();const submit=dialog.querySelector('#pairing-form button');if(submit)submit.disabled=false;}
}
async function resumePairedView(){
  if(status.authorizationRequired&&!status.authorized){showSettings();return;}
  if(!pairingClient||pairingBusy)return;pairingBusy=true;pairingError='';updatePairingStatus();
  try{await pairingClient.start();try{localStorage.setItem('aster-companion-enabled-v1','yes');}catch{}}
  catch(error){pairingError=error.message;}finally{pairingBusy=false;if(pairingOpen)showPairing();else updatePairingStatus();}
}
async function revokePairedViews(){
  if(!pairingClient||pairingBusy)return;pairingBusy=true;pairingError='';updatePairingStatus();
  try{await pairingClient.revoke();try{localStorage.removeItem('aster-companion-enabled-v1');}catch{}toast('Paired views disconnected.');}
  catch(error){pairingError=error.message;}finally{pairingBusy=false;if(pairingOpen)showPairing();}
}
function accessSettingsHTML(){
  if(!status.authorizationRequired)return `<div class="settings-group"><h3>${status.configured?'AI configuration found':'Connect an AI provider'}</h3><p>${status.configured?`OpenAI · ${e(status.model)}. Credentials have not been tested. A real request will confirm whether this connection works.`:'Recording, notes, and memory already work locally. Add your own OpenAI API key to enable transcription, contextual answers, and research.'}</p><code class="command">cd personal-assistant<br>python3 configure_ai.py</code><p>The key stays on the local server. API usage is billed by your provider.</p><div class="form-actions">${button('refresh-status','Check configuration','arrow','small')}</div></div>`;
  return `<div class="settings-group"><h3>${status.authorized?'Your private companion is ready':'Unlock your private assistant'}</h3><p>${status.authorized?'This browser tab can use your assistant and connect its selected cards to your glasses.':'Enter the private access code supplied with this preview. No account is needed. Your glasses use a separate six-digit pairing code.'}</p>${status.authorized?`<p>${status.configured?`OpenAI · ${e(status.model)}. A real request will confirm the connection.`:'AI is not configured on the server yet. Notes and the example still work.'}</p><div class="form-actions">${button('refresh-status','Check connection','arrow','small')}${button('lock-companion','Lock this tab','','small')}</div>`:`<form id="access-form"><label class="field"><span>Private access code</span><input name="code" type="password" aria-label="Private access code" autocomplete="off" autocapitalize="off" spellcheck="false" maxlength="256" required ${disabled(accessBusy)}></label><button class="button primary" type="submit" ${disabled(accessBusy)}>${accessBusy?'Connecting…':'Unlock assistant'}</button></form>`}${accessError?`<p class="error-inline" role="alert">${e(accessError)}</p>`:''}<p class="hint">Your access code is never saved. A private session stays in this browser tab for up to seven days; use Lock this tab to remove it. The AI provider key stays on the server.</p></div>`;
}
function showSettings(){
  if(remoteHUDOperations){hudNotice('Set up on companion','Open Settings on the web companion before asking.');return;}
  openDialog('An assistant that’s yours.',`<p class="dialog-copy">Control what Aster remembers, how it answers, and when your information leaves this device.</p><div class="setting-row"><span>Answer style</span><select id="preference-detail" ${disabled(!storageReady)}><option value="concise" ${preferences.detail==='concise'?'selected':''}>Short and direct</option><option value="detailed" ${preferences.detail==='detailed'?'selected':''}>A little more detail</option></select></div>${accessSettingsHTML()}<div class="settings-group"><h3>What you share</h3><p>Aster sends audio when you choose Transcribe or explicitly start live context. Live context uploads captured segments automatically until you Pause or Stop. Questions send confirmed meeting text and explicitly selected memory.</p></div><div class="settings-group"><h3>Glasses & Neural Band</h3><p>Pair once to ask questions, research and save answers directly on your glasses. Use the native text composer to enter a question. Recording uses this device’s microphone; continuous ambient listening is not part of this web app. The square preview shows the optional Companion view. Native composer, band input and readability still need device testing.</p></div><div class="settings-group"><h3>Your memory</h3><p>Saved notes and recordings live in this browser on this address. They aren’t synced or backed up. You can edit or delete memories, export notes, and download recordings. Saved notes and preferences are optional; preview them before sending. Pausing a note excludes it from answers. Deleting a source also removes saved answers that copied it.</p></div>`);
  settingsOpen=true;
  if(status.authorizationRequired&&!status.authorized)dialog.querySelector('#access-form input')?.focus({preventScroll:true});
}
function companionAccess(){
  if(!accessClient)accessClient=new CompanionAccess({onExpired:()=>{
    status={...status,configured:false,authorized:false,token:null};accessError='Your private session expired. Enter the access code again.';pairingClient?.stop();pausePrivateCapture();render();if(settingsOpen)showSettings();
  }});
  return accessClient;
}
async function authorizedFetch(path,options={}){
  let target=path,requestOptions=options;
  if(status.authorizationRequired&&path==='/api/ask/stream'&&options.method==='POST'){
    const endpoint=hostedStreamEndpoint(document.querySelector('meta[name="aster-stream-endpoint"]')?.getAttribute?.('content'));
    if(endpoint){target=endpoint;requestOptions={...options,credentials:'omit',mode:'cors',redirect:'error'};}
  }
  return status.authorizationRequired||accessClient?companionAccess().request(target,requestOptions):fetch(target,requestOptions);
}
async function refreshStatus(){
  const serial=++statusSerial,credential=companionAccess().token;
  try{
    const response=await companionAccess().request('/api/status',{cache:'no-store'});if(!response.ok)throw new Error();
    const data=await response.json();
    if(serial!==statusSerial||credential!==companionAccess().token)return;
    if(data.authorizationRequired){
      if(!data.authorized){companionAccess().clear();pairingClient?.stop();pausePrivateCapture();}
      status={...data,providerConfigured:Boolean(data.configured),configured:Boolean(data.configured&&data.authorized),token:data.authorized?companionAccess().token:null};
    }else status=data;
  }catch{if(serial!==statusSerial||credential!==companionAccess().token)return;status={...status,configured:false,token:null};}
  render();
}
async function unlockCompanion(code){
  if(accessBusy)return;accessBusy=true;accessError='';showSettings();
  try{
    await companionAccess().unlock(code);await refreshStatus();
    if(!status.authorized)throw new Error('The private session could not be confirmed. Try again.');
    accessError='';showSettings();toast('Your private assistant is ready. Pair your glasses with their six-digit code to use Aster there.');
    try{if(localStorage.getItem('aster-companion-enabled-v1')==='yes')pairingClient?.start().catch(()=>{});}catch{}
  }catch(error){accessError=error.message||'The private connection is unavailable. Try again.';showSettings();}
  finally{accessBusy=false;if(settingsOpen)showSettings();}
}
function pausePrivateCapture(){
  if(liveStarting&&(!liveController||liveController.state==='idle')){
    liveGeneration++;liveStarting=false;liveIntent='stopped';
    if(current.kind!=='example')void persistLiveStatus(current.id,{state:'stopped',updatedAt:new Date().toISOString()});
  }
  liveController?.pause().catch(failure);
}
async function lockCompanion(){
  pairingClient?.stop();companionAccess().clear();status={...status,configured:false,authorized:false,token:null};pausePrivateCapture();accessError='';showSettings();render();toast('This tab is locked. Your saved notes are still here.');
}
function resetQuestion(){requestSerial++;abortController?.abort();abortController=null;busy=false;answer=null;liveDraft=null;askError='';question='';hudAnswer=false;hudPage=0;editing=false;hudStep=null;hudFlow.menu=null;hudFlow.notice=null;}
function openSession(id){
  if(editing){toast('Save or cancel your notes before changing meetings.');return;}
  if(liveIsActive()&&current.id===id){view='meeting';render();return;}
  if(activeCapture()&&current.id!==id){toast('Finish the current recording before changing meetings.');return;}
  const session=selectedSession(id);if(!session)return;
  if(current.id!==id){resetBriefDraft();hudBrief=null;}
  liveGeneration++;liveController?.cancel();liveController=null;liveError='';liveIntent='';
  resetQuestion();current=session;view='meeting';recordError='';render();
}
function liveIsActive(){return Boolean(liveStarting||(liveController&&liveController.state!=='idle'));}
function captureElapsed(){return liveIsActive()?liveController?.elapsedMs()||0:recorder?.elapsedMs()||0;}
function liveFailedAudioHTML(segment){
  if(liveDownload&&liveDownload.id!==segment?.id){URL.revokeObjectURL(liveDownload.url);liveDownload=null;}
  if(!segment?.blob?.size)return '';
  if(!liveDownload)liveDownload={id:segment.id,url:URL.createObjectURL(segment.blob)};
  const extension=segment.mimeType?.includes('mp4')?'m4a':segment.mimeType?.includes('ogg')?'ogg':'webm';
  return `<a class="button small" href="${e(liveDownload.url)}" download="aster-pending-audio.${extension}">${icon('download')}Download failed segment</a>`;
}
function livePanelHTML(){
  const snapshot=liveController?.snapshot()||{state:'idle',pending:0,error:'',canRetry:false};
  const recovery=liveFailedAudioHTML(snapshot.failedSegment);
  const active=liveIsActive(),state=snapshot.state;
  const confirmed=recentLiveContext(current);
  const interrupted=current.liveStatus?.state==='interrupted';
  if(!active)return `<section class="live-launch" aria-label="Live meeting context"><div class="live-launch-icon">${icon('mic')}</div><div><h3>Keep up with the conversation.</h3><p>${interrupted?'The previous listening session ended. Confirmed text is kept; restart when you’re ready.':'Start listening to add confirmed speech to this meeting as you go.'}</p>${liveError?`<p class="live-error" role="alert">${e(liveError)}</p>`:''}</div>${button('live-setup','Start live context','spark','small',disabled(!storageReady||activeCapture()||Boolean(transcribing)||editing))}</section>`;
  const listening=state==='listening';
  const label=state==='requesting'?'Waiting for microphone permission':liveStarting?'Preparing live context':listening?'Listening to this meeting':state==='draining'?(liveIntent==='paused'?'Microphone off · finishing captured speech':'Microphone off · finishing transcription'):snapshot.error?'Listening paused':state==='paused'?'Microphone off · paused':'Microphone off';
  return `<section class="live-panel ${listening?'is-listening':''}" aria-label="Live meeting context"><div class="live-panel-head"><div><span class="live-signal ${listening?'active':''}"></span><strong>${e(label)}</strong>${listening?'<span class="live-audio-level" aria-hidden="true"><span id="live-level"></span></span>':''}</div><span class="live-clock" data-live-clock>${formatTime(captureElapsed())}</span></div><div class="live-context-status"><span>${confirmed.segments.length?`Confirmed through ${formatTime(confirmed.throughMs)}`:'Waiting for the first confirmed speech'}</span><span>${snapshot.pending||0} audio ${(snapshot.pending||0)===1?'segment':'segments'} pending</span></div><p class="live-lag-note">Speech arrives in roughly 12-second segments plus transcription time. Questions use confirmed text only.</p>${snapshot.error||liveError?`<p class="live-error" role="alert">${e(snapshot.error||liveError)}</p>`:''}<div class="live-panel-controls">${listening?button('live-pause','Pause listening','pause','small'):state==='paused'&&!snapshot.pending?button('live-resume','Resume listening','play','small'):''}${snapshot.canRetry?button('live-retry','Retry transcription','arrow','small'):''}${recovery}${button('live-stop',state==='requesting'?'Cancel microphone request':'Stop listening','stop','small',disabled(state==='draining'))}${snapshot.pending&&!listening&&state!=='requesting'?button('live-discard','Discard pending audio','','small'):''}${confirmed.segments.length?button('live-context','View recent context','file','small'):''}</div><p class="live-sharing-note">${listening?'Microphone on · audio is sent automatically to OpenAI':'Microphone off · captured audio may still be transcribing'}. Confirmed text is saved locally. Live audio is not archived.</p></section>`;
}
function showLiveSetup(){
  if(!storageReady||activeCapture()||editing||transcribing){toast('Finish the current capture or edit first.');return;}
  if(!status.configured){showSettings();return;}
  openDialog('Be here. Let Aster keep the thread.',`<p class="dialog-copy">Start when everyone is ready to be recorded. Aster uses this computer’s microphone and automatically sends short audio segments to OpenAI for transcription.</p><div class="live-consent-detail"><span>${icon('mic')}Listening starts only after you choose Start listening.</span><span>${icon('file')}Confirmed speech is saved in this meeting. Live audio is kept only while waiting for transcription.</span><span>${icon('clock')}Expect roughly 12 seconds plus transcription time. Short recording boundaries can miss speech.</span><span>${icon('shield')}Pause or Stop releases the microphone immediately. Captured speech finishes transcribing unless you discard it.</span></div><p class="hint">Requires internet. Provider usage is billed to your API account. Listening stops after 30 minutes; restart explicitly to continue.</p><div class="form-actions">${button('close-dialog','Cancel','','small')}${button('live-start','Start listening','mic','primary')}</div>`);
}
function publishSession(session){
  const index=sessions.findIndex(s=>s.id===session.id),existing=sessions[index];
  if(existing&&existing.revision>session.revision)session={...existing,liveStatus:session.liveStatus||existing.liveStatus};
  if(index>=0)sessions[index]=session;
  if(current.id===session.id)current=session;
}
function persistLiveStatus(sessionId,value){
  liveStatusQueue=liveStatusQueue.catch(()=>{}).then(async()=>{
    const updated=await storage.setLiveState(sessionId,value);publishSession(updated);
  }).catch(error=>{liveError=`Listening state could not be saved: ${error.message}`;});
  return liveStatusQueue;
}
async function startLiveContext(){
  if(liveIsActive()||activeCapture()||editing||transcribing||!storageReady)return;
  if(!status.configured){showSettings();return;}
  liveStarting=true;liveError='';liveIntent='';const generation=++liveGeneration;closeDialog();render();
  try{
    if(generation!==liveGeneration)return;
    if(current.kind==='example'){
      const session=newMeeting('Live meeting');await storage.put('sessions',session);sessions.unshift(session);
      if(generation!==liveGeneration){render();return;}
      resetBriefDraft();resetQuestion();current=session;view='meeting';
    }
    if(generation!==liveGeneration)return;
    const sessionId=current.id;
    const startup=liveStatusQueue.catch(()=>{}).then(()=>storage.setLiveState(sessionId,{state:'active',updatedAt:new Date().toISOString()}));
    liveStatusQueue=startup.catch(()=>{});publishSession(await startup);
    if(generation!==liveGeneration)return;
    liveController=new LiveCapture({
      transcribe:async(blob,signal,segment)=>{
        if(generation!==liveGeneration||signal.aborted)throw new DOMException('Listening cancelled','AbortError');
        if(status.authorizationRequired&&!status.authorized)throw new Error('Your private session is locked. Unlock on the companion, then retry the retained audio.');
        const response=await authorizedFetch('/api/transcribe/segment',{method:'POST',headers:{'Content-Type':segment.mimeType||blob.type||'audio/webm','X-Aster-Token':status.token||'','X-Aster-Live':'1','X-Aster-Segment':segment.id},body:blob,signal});
        const data=await response.json();if(!response.ok)throw new Error(data.error?.message||'Transcription did not finish.');
        if(data.segmentId!==segment.id)throw new Error('A transcript could not be matched to its audio segment.');
        return data.text||'';
      },
      onTranscript:async(text,segment,signal)=>{
        if(generation!==liveGeneration||signal?.aborted)throw new DOMException('Listening cancelled','AbortError');
        const updated=await storage.appendLiveSegment(sessionId,segment,text,signal);
        if(generation!==liveGeneration||signal?.aborted)return;
        publishSession(updated);answerCache.entries.clear();render();
      },
      onState:(state,snapshot)=>{
        if(generation!==liveGeneration)return;
        const persisted=state==='listening'?'active':state==='paused'?'paused':state==='idle'?'stopped':null;
        if(persisted)void persistLiveStatus(sessionId,{state:persisted,runId:snapshot.runId,updatedAt:new Date().toISOString()});
        render();
      },
      onBacklog:()=>{if(generation===liveGeneration)render();},
      onError:error=>{if(generation===liveGeneration){liveError=error.message;render();}},
      onLevel:level=>{const meter=document.querySelector('#live-level');if(meter)meter.style.width=`${Math.round(level*100)}%`;}
    });
    await liveController.start();
  }catch(error){if(generation===liveGeneration){liveError=error.message;toast(liveError);if(current.kind!=='example')await persistLiveStatus(current.id,{state:'stopped',updatedAt:new Date().toISOString()});}}
  finally{if(generation===liveGeneration){liveStarting=false;render();}}
}
async function pauseLiveContext(){
  if(!liveController)return;liveIntent='paused';liveError='';await liveController.pause();render();
}
async function stopLiveContext(){
  if(liveStarting||liveController?.state==='requesting'){liveGeneration++;liveStarting=false;liveController?.cancel();if(current.kind!=='example')await persistLiveStatus(current.id,{state:'stopped',updatedAt:new Date().toISOString()});render();return;}
  if(!liveController){liveGeneration++;liveStarting=false;render();return;}
  liveIntent='stopped';await liveController.stop();await liveStatusQueue;render();
}
async function resumeLiveContext(){
  if(!status.configured){showSettings();return;}
  if(!liveController||liveController.state!=='paused')return;liveIntent='';liveError='';await liveController.resume();render();
}
async function discardLivePending(){
  const sessionId=current.id;liveGeneration++;liveStarting=false;liveController?.cancel();liveIntent='stopped';liveError='';
  await persistLiveStatus(sessionId,{state:'stopped',updatedAt:new Date().toISOString()});closeDialog();render();toast('Pending audio discarded. Confirmed text is kept.');
}
async function askRecentSpeech(){
  if(busy||editing)return;
  const recent=recentLiveContext(current);
  if(!recent.context.trim()){toast('No live speech has been confirmed yet. Start live context or wait for the pending segment.');return;}
  await ask('Briefly explain what was just discussed, any explicit decisions, and anything still unresolved. Do not infer agreement or speaker identities.','context',{context:recent.context,contextLabel:'Latest confirmed speech · last two minutes',capturedThroughMs:recent.throughMs,capturedThroughAt:recent.throughAt});
}

async function persistCurrent(){
  if(current.kind==='example')throw new Error('Create a meeting to save your own context.');
  const snapshot=current;await storage.put('sessions',snapshot);
  const index=sessions.findIndex(s=>s.id===snapshot.id);if(index<0)sessions.unshift(snapshot);else sessions[index]=snapshot;
}
async function createMeeting(title){if(activeCapture())throw new Error('Finish the recording before starting another meeting.');const session=newMeeting(title);await storage.put('sessions',session);sessions.unshift(session);resetBriefDraft();resetQuestion();current=session;view='meeting';recordError='';render();return session;}
async function saveContext(){
  if(liveIsActive())throw new Error('Stop live context before editing meeting notes.');
  const text=editDraft.trim();
  if(current.kind==='example'){await createMeeting('My meeting notes');}
  const updated={...current,transcript:text,revision:current.revision+1,contextEpoch:(current.contextEpoch||0)+1,liveEntries:[]};
  await storage.put('sessions',updated);if(current.id===updated.id)current=updated;sessions=sessions.map(s=>s.id===updated.id?updated:s);editing=false;render();toast('Meeting context saved.');
}
async function startCapture(){
  if(activeCapture())return;
  if(editing){toast('Save or cancel your context edits before recording.');return;}
  // Claim synchronously before any storage await to prevent double capture.
  starting=true;const serial=++captureSerial;render();
  try{
  if(current.kind==='example'){
    const session=newMeeting('New meeting');await storage.put('sessions',session);sessions.unshift(session);resetBriefDraft();resetQuestion();current=session;view='meeting';
  }
  recordError='';
  const clip={id:crypto.randomUUID(),sessionId:current.id,createdAt:new Date().toISOString(),status:'recording'};
  await storage.put('clips',clip);
  const capture={clip,queue:Promise.resolve(),failed:false};recording=capture;
  const savePart=blob=>{capture.queue=capture.queue.then(()=>capture.failed?undefined:storage.addChunk(clip.id,blob)).catch(()=>{capture.failed=true;recordError='Local storage could not keep up. Finish and download this recording to keep it.';const old=document.querySelector('.record-warning');if(old)old.textContent=recordError;else render();});return capture.queue;};
  recorder=new Recorder({
    onState:state=>{if(serial!==captureSerial)return;if(state==='stopping')finishing=true;render();},
    onLevel:level=>{const meter=document.querySelector('#level');if(meter)meter.style.width=`${Math.round(Math.min(1,Math.max(0,level))*100)}%`;},
    onChunk:savePart,
    onError:error=>{if(serial!==captureSerial)return;recordError=error.message||'Recording was interrupted.';render();},
    onComplete:result=>{completeCapture(capture,result).catch(failure);}
  });
  const localRecorder=recorder;
  try{const started=await localRecorder.start();if(!started){await storage.remove('clips',clip.id);if(serial===captureSerial){recording=null;finishing=false;}}}
  catch(error){await storage.remove('clips',clip.id).catch(()=>{});if(serial===captureSerial){recording=null;finishing=false;recordError=error.message;}}
  }finally{if(serial===captureSerial){starting=false;render();}}
}
async function completeCapture(capture,result){
  finishing=true;render();
  await capture.queue;
  const clip={...capture.clip,...result,status:'saved'};
  if(!result.blob?.size){await storage.remove('clips',clip.id).catch(()=>{});recordError='No audio was captured. Try another input or add notes instead.';}
  else{
    try{await storage.finishClip(clip);}catch{clip.status='unsaved';recordError='This recording could not be saved. Download it before leaving this page.';}
    clips.push(clip);
  }
  recording=null;finishing=false;render();if(result.blob?.size)toast(clip.status==='saved'?'Moment saved. Transcribe it when you’re ready.':'Download this moment now to keep it.');
}
async function markMoment(){
  if(current.kind==='example'){toast('In your own meeting, a pinch marks the current recording time.');return;}
  const mark={id:crypto.randomUUID(),atMs:captureElapsed(),clipId:recording?.clip.id||null,label:activeCapture()?'Moment to revisit':'Context marked for later',createdAt:new Date().toISOString()};
  publishSession(await storage.addMark(current.id,mark));render();toast('Moment marked.');
}
async function api(path,body,contentType='application/json',signal){
  if(!status.token)await refreshStatus();
  if(status.authorizationRequired&&!status.authorized){showSettings();throw new Error('Unlock your private assistant on the companion first.');}
  const response=await authorizedFetch(path,{method:'POST',headers:{'Content-Type':contentType,'X-Aster-Token':status.token||''},body:contentType==='application/json'?JSON.stringify(body):body,signal});
  const data=await response.json();
  if(!response.ok)throw new Error(data.error?.message||'The request did not complete. Please try again.');
  return data;
}
async function transcribe(id){
  const clip=clips.find(c=>c.id===id);if(!clip||transcribing||clip.transcribed)return;
  if(!status.configured){showSettings();return;}
  transcribing=id;const sessionId=clip.sessionId;
  render();
  try{
    const result=await api('/api/transcribe',clip.blob,clip.mimeType||clip.blob.type);
    if(!result.text?.trim())throw new Error('No speech was returned. Listen to the recording or add notes manually.');
    const session=sessions.find(s=>s.id===sessionId);
    if(!session)throw new Error('The meeting no longer exists.');
    const addition=`[Audio transcription · ${dateLabel(clip.createdAt)}]\n${result.text.trim()}`;
    const updated={...session,transcript:[session.transcript,addition].filter(Boolean).join('\n\n'),revision:session.revision+1};
    if(updated.transcript.length>40000)throw new Error('This meeting’s context is full. Download the recording and transcribe it in a new meeting.');
    const updatedClip={...clip,transcribed:true};
    await storage.saveTranscription(updated,updatedClip);sessions=sessions.map(s=>s.id===sessionId?updated:s);
    if(current.id===sessionId)current=updated;
    clips=clips.map(c=>c.id===clip.id?updatedClip:c);
    toast('Transcript added. Review it, then ask Aster.');
  }catch(error){toast(error.message);}finally{transcribing=null;render();}
}
function exampleAnswer(key){
  activateWearerSelection();
  liveDraft=null;
  const fixture=EXAMPLE_ANSWERS[key];answer={...structuredClone(fixture),id:crypto.randomUUID(),sessionId:current.id,revision:current.revision,context:current.transcript};question='';askError='';hudAnswer=true;hudPage=0;render();
}
async function ask(text,mode=askMode,options={}){
  const trimmed=text.trim();if(busy)return;if(!trimmed){toast('Add a question first.');return;}
  if(editing){toast('Save your context edits first.');return;}
  if(mode==='research'){if(research.busy||briefWorkspace.attaching){toast('Finish the current research first.');return;}research.briefOrigin=null;research.query=trimmed;research.useContext=true;research.useMemory=options.useMemory??askUseMemory;research.followup=null;hudBrief=null;openResearch();await launchResearch(options.memoryEvidence?{memoryEvidence:options.memoryEvidence}:{});return;}
  const evidence=options.memoryEvidence??(askUseMemory?selectMemoryEvidence(memories,trimmed):[]);
  question=trimmed;askMode='context';askError='';answer=null;hudAnswer=false;hudPage=0;
  if(!status.configured){askError='Connect an AI provider to answer your own questions. You can still record, add notes, and save memories locally.';render();return;}
  const context=options.context??current.transcript;
  if(!context.trim()&&(!evidence.length||mode==='summary')){askError='Add notes or transcribe a recording so Aster has context for this question. You can also select relevant saved information for a question.';render();return;}
  if(!memoryEvidenceIsCurrent(evidence,memories)){askError='A selected memory changed. Review the preview and ask again.';render();return;}
  activateWearerSelection();
  const recent=recentLiveContext(current);
  const snapshot={sessionId:current.id,revision:current.revision,context,contextEpoch:current.contextEpoch,contextLabel:options.contextLabel||'Confirmed meeting context',capturedThroughMs:options.capturedThroughMs??recent.throughMs,capturedThroughAt:options.capturedThroughAt??recent.throughAt,memoryEvidence:structuredClone(evidence),...evidenceDependencies(evidence)};
  const task={question:trimmed,context:snapshot.context,mode,speed:'quick',memories:personalMemoryToProvider(evidence),preference:preferences.detail==='detailed'?'Explain with a little more detail.':'Keep answers brief, direct, and readable at a glance.'};
  const cached=answerCache.get(task);
  if(cached){answer={...cached,...snapshot,id:crypto.randomUUID(),question:trimmed,label:'Recent answer · unchanged context',firstTokenMs:null,elapsedMs:0};liveDraft=null;question='';hudAnswer=true;hudPage=0;render();return;}
  const navigation=wearerNavigation,serial=++requestSerial;abortController=new AbortController();busy=true;meetingStage='Reading the selected context…';liveDraft={...snapshot,question:trimmed,answer:'',state:'running'};render();
  try{
    let data=null,streamError='';
    await streamAnswer(task,{token:status.token,fetchImpl:authorizedFetch,signal:abortController.signal,onEvent:event=>{
      if(serial!==requestSerial)return;
      if(event.type==='delta'){liveDraft.answer+=event.text||'';scheduleStreamPaint();}
      if(event.type==='status'){meetingStage=event.message||'Working…';scheduleStreamPaint();}
      if(event.type==='done')data=event;
      if(event.type==='error')streamError=event.error?.message||'The answer did not finish.';
    }});
    if(serial!==requestSerial||current.id!==snapshot.sessionId)return;
    if(!data?.answer?.trim())throw new Error(streamError||'The provider returned no answer. Try again.');
    if(answerEvidenceCurrent(snapshot))answerCache.set(task,data);
    answer={...snapshot,id:crypto.randomUUID(),question:trimmed,answer:data.answer,sources:data.sources||[],firstTokenMs:data.firstTokenMs,elapsedMs:data.elapsedMs,label:mode==='summary'?'AI meeting recap · review before relying':'AI answer · selected context'};
    liveDraft=null;question='';if(navigation===wearerNavigation){hudAnswer=true;hudPage=0;}
  }catch(error){if(serial===requestSerial&&error.name!=='AbortError'){askError=error.message;if(liveDraft)liveDraft.state='error';}}
  finally{if(serial===requestSerial){busy=false;abortController=null;render();}}
}
async function saveAnswer({withUndo=false}={}){
  if(savingAnswer||!storageReady)return;
  if(!answer||!answerEvidenceCurrent(answer)){toast('Ask again using the current meeting and saved information before saving.');return;}
  if(memories.some(m=>m.answerId===answer.id)){toast('This answer is already in your memory.');return;}
  savingAnswer=true;
  try{
    const memory={...answerToMemory(answer,current),kind:'answer',memoryType:'note',enabled:true,answerId:answer.id,memoryEvidence:answer.memoryEvidence||[],...evidenceDependencies(answer.memoryEvidence||[]),sourceSnapshot:[answer.context,...(answer.memoryEvidence||[]).map(m=>`Saved ${m.kind}: ${m.title}\n${m.text}`)].filter(Boolean).join('\n\n')};
    const result=await storage.saveMemoryResult(memory,{withUndo});if(withUndo)hudLatestUndo=result;memories.unshift(memory);render();toast('Saved with its original evidence. You can edit or remove it anytime.');
  }finally{savingAnswer=false;}
}
function sourceDialog(text,title='The context behind this answer'){openDialog(title,`<p class="dialog-copy">This is the captured context used here. It may differ from later edits.</p><div class="evidence-text">${e(text||'No meeting context was provided.')}</div>`);}
function showMemoryEditor(id){
  const brief=memories.find(m=>m.id===id&&m.kind==='meeting-brief'&&m.brief?.reviewed);if(brief){openFollowThrough();toast('Edit a reviewed item or mark a next step complete here.');return;}
  const memory=memories.find(m=>m.id===id),kind=memoryKind(memory),targetMissing=memory?.replacesId&&!memories.some(m=>m.id===memory.replacesId);
  openDialog(memory?'Edit a memory':'Something worth remembering',`<form id="memory-form" data-id="${e(id||'')}"><label class="field"><span>Title</span><input name="title" required maxlength="150" value="${e(memory?.title||'')}" placeholder="For example: project budget"></label><label class="field" for="memory-kind"><span>Memory type</span><select id="memory-kind" name="kind">${['note','preference','correction'].map(type=>`<option value="${type}" ${kind===type?'selected':''}>${type[0].toUpperCase()+type.slice(1)}</option>`).join('')}</select></label><p class="hint">Notes keep information. Preferences guide answer style. Corrections update a specific saved fact.</p><label class="field" for="memory-replacement" id="memory-replacement-field" ${kind!=='correction'?'hidden':''}><span>Which memory does this correct? (optional)</span><select id="memory-replacement" name="replacesId"><option value="">Standalone correction</option>${targetMissing?`<option value="${e(memory.replacesId)}" selected>Original unavailable · choose another or unlink</option>`:''}${memories.filter(m=>m.id!==id).map(m=>`<option value="${e(m.id)}" ${m.id===memory?.replacesId?'selected':''}>${e(m.title)}</option>`).join('')}</select></label><label class="field"><span>What should Aster keep?</span><textarea name="text" required maxlength="20000" placeholder="A useful note, a correction, or a preference…">${e(memory?.text||'')}</textarea></label><label class="memory-enabled"><input id="memory-enabled" name="enabled" type="checkbox" ${memory?.enabled!==false?'checked':''}>Available when I select saved information</label><p class="hint">${memory?.sourceSnapshot?'The original answer evidence stays attached.':'Saved locally. Meeting and research requests include memory only when selected.'} An enabled correction replaces its linked note in answers; the earlier note stays in history.</p><div class="form-actions"><button class="button primary" type="submit">${icon('bookmark')}Save memory</button></div></form>`);dialog.querySelector('input')?.focus();
}
function exportMemory(){
  const data={product:'Aster',exportedAt:new Date().toISOString(),memories};const url=URL.createObjectURL(new Blob([JSON.stringify(data,null,2)],{type:'application/json'}));const link=document.createElement('a');link.href=url;link.download='aster-memory.json';link.click();setTimeout(()=>URL.revokeObjectURL(url),3000);toast('Memory export downloaded. Audio is downloaded separately.');
}
async function hudMove(delta){
  if(hudFlow.notice||hudIsWorking())return;
  if(hudFlow.menu){hudFlow.menu.index=Math.max(0,Math.min(hudFlow.menu.index+delta,hudFlow.menu.items.length-1));refreshHUD();return;}
  if(hudStep){const length=nextStepIsCurrent(hudStep.snapshot,memories)?nextStepDisplayPages(hudStep.snapshot).length:1;hudPage=Math.max(0,Math.min(hudPage+delta,length-1));refreshHUD();return;}
  const brief=briefHUDState();if(brief){hudPage=Math.max(0,Math.min(hudPage+delta,brief.pages.length-1));refreshHUD();return;}
  const item=view==='research'?research.run:answer;
  if(hudAnswer&&item?.answer){const length=hudAnswerPages(item).length;hudPage=Math.max(0,Math.min(hudPage+delta,length-1));}
  else hudIndex=Math.max(0,Math.min(hudIndex+delta,hudChoices.length-1));
  refreshHUD();
}
async function handleAction(action,node){
  const writes=new Set(['live-setup','live-start','live-resume','live-retry','live-discard-confirm','new','rename','edit-context','save-context','record','mark','transcribe','save-answer','save-memory-answer','save-reviewed-brief','edit-brief-draft-item','edit-saved-brief-item','attach-brief-research','toggle-brief-question','toggle-memory','new-memory','edit-memory','delete-memory','confirm-delete-memory','delete-session','confirm-delete-session']);
  if(writes.has(action)&&!storageReady){toast(storageError||'Local storage is not ready.');return;}
  switch(action){
    case 'live-setup':showLiveSetup();break;
    case 'live-start':await startLiveContext();break;
    case 'live-pause':await pauseLiveContext();break;
    case 'live-stop':await stopLiveContext();break;
    case 'live-resume':await resumeLiveContext();break;
    case 'live-retry':if(!status.configured){showSettings();break;}liveError='';await liveController?.retryPending();render();break;
    case 'live-context':sourceDialog(recentLiveContext(current).context,'Latest confirmed speech');break;
    case 'live-discard':openDialog('Discard pending audio?',`<p class="dialog-copy">Stop listening and cancel pending transcription. Unconfirmed audio will be discarded. Confirmed text already saved in this meeting stays.</p><div class="form-actions">${button('close-dialog','Keep pending audio','','small')}${button('live-discard-confirm','Discard pending audio','trash','danger')}</div>`);break;
    case 'live-discard-confirm':await discardLivePending();break;
    case 'quick-recent':await askRecentSpeech();break;
    case 'ask-latest-speech':await askWithLatestSpeech();break;
    case 'workspace':hudStep=null;hudFlow.menu=null;hudFlow.notice=null;view='meeting';render();break;
    case 'follow-through':openFollowThrough();break;
    case 'generate-brief':await generateMeetingBrief();break;
    case 'cancel-brief':resetBriefDraft();briefWorkspace.error='Brief cancelled. Nothing was saved.';render();break;
    case 'discard-brief-draft':if(!briefWorkspace.saving){resetBriefDraft();render();}break;
    case 'save-reviewed-brief':await saveReviewedBrief();break;
    case 'brief-filter':briefWorkspace.filter=node.dataset.filter;render();break;
    case 'brief-draft-source':sourceDialog(briefWorkspace.draft?.sourceSnapshot,'Context captured for this draft');break;
    case 'brief-saved-source':sourceDialog(memories.find(m=>m.id===node.dataset.memoryId)?.sourceSnapshot,'Context behind this reviewed brief');break;
    case 'brief-open-meeting':openSession(node.dataset.sessionId);break;
    case 'edit-brief-draft-item':showBriefItemEditor(node.dataset.itemId);break;
    case 'edit-saved-brief-item':showBriefItemEditor(node.dataset.itemId,node.dataset.memoryId);break;
    case 'research-brief-question':prepareBriefResearch(node.dataset.memoryId,node.dataset.itemId);break;
    case 'attach-brief-research':await attachBriefResearch();break;
    case 'toggle-brief-question':await toggleReviewedQuestion(node.dataset.memoryId,node.dataset.itemId);break;
    case 'open-brief-research':openSavedResearch(node.dataset.id);break;
    case 'back-to-brief-question':returnToBriefQuestion();break;
    case 'preview-brief-question':showBriefQuestionPreview(node.dataset.memoryId,node.dataset.itemId);break;
    case 'clear-brief-research-origin':if(!research.busy&&!briefWorkspace.attaching){const query=research.query;clearResearch();research.query=query;research.useContext=false;render();}break;
    case 'research':openResearch();break;
    case 'research-meeting':if(research.busy||briefWorkspace.attaching){toast('Finish the current research first.');break;}research.briefOrigin=null;research.followup=null;hudBrief=null;research.useContext=true;if(question.trim())research.query=question.trim();openResearch();document.querySelector('#research-question')?.focus();break;
    case 'speed-quick':if(!research.busy){research.speed='quick';render();}break;
    case 'speed-thorough':if(!research.busy){research.speed='thorough';render();}break;
    case 'research-prompt':if(!research.busy){research.followup=null;research.query=node.dataset.prompt;render();document.querySelector('#research-question')?.focus();}break;
    case 'clear-followup':if(!research.busy){research.followup=null;render();}break;
    case 'cancel-research':research.serial++;research.controller?.abort();research.controller=null;research.busy=false;if(research.run)research.run={...research.run,state:'cancelled',elapsedMs:performance.now()-research.startedAt};render();break;
    case 'retry-research':if(research.run){research.query=research.run.question;await launchResearch();}break;
    case 'save-research':await saveResearch();break;
    case 'research-source':{const run=research.run;sourceDialog(run.originalContextSnapshot||[run.context?`Supplied context: ${run.sourceTitle}\n${run.context}`:'',...(run.memories||[]).map(m=>`Saved note: ${m.title}\n${m.text}`)].filter(Boolean).join('\n\n'),'Context included in this research');break;}
    case 'research-followup':{
      const prior=research.run;if(!prior||!runIsCurrent(prior,current,memories,sessions)){toast('The earlier answer’s sources changed. Ask again before following it.');break;}
      const savedMemoryId=prior.savedMemoryId||memories.find(m=>m.runId===prior.id)?.id;
      const saved=savedMemoryId?memories.find(m=>m.id===savedMemoryId):null;
      if(savedMemoryId&&(!saved||saved.title!==prior.question||saved.text!==prior.answer)){toast('The saved answer changed. Open it again before following it.');break;}
      const used=[...(prior.memoryEvidence||prior.memories||[]),...(savedMemoryId?[snapshotMemoryEvidence(savedMemoryId,memories)]:[])];
      research.followup={question:prior.question,answer:prior.answer,sources:prior.sources,savedMemoryId,sessionId:prior.sessionId,revision:prior.revision,contextEpoch:prior.contextEpoch,parentContextEvidence:prior.parentContextEvidence||[],memoryEvidence:used,relatedSessionIds:prior.relatedSessionIds,relatedMemoryIds:prior.relatedMemoryIds,briefOrigin:prior.briefOrigin||null};
      research.query='';render();document.querySelector('#research-question')?.focus();break;
    }
    case 'open-research':openSavedResearch(node.dataset.id);break;
    case 'tool-web':if(!status.configured)showSettings();else document.querySelector('#research-question')?.focus();break;
    case 'tool-calculate':openCalculator();break;
    case 'tool-context':sourceDialog(current.transcript,`Current meeting: ${e(current.title)}`);break;
    case 'tool-memory':openDialog('Find something you kept.',`<p class="dialog-copy">Search saved notes locally. You choose whether a research request can use them.</p><label class="field"><span>Search memory</span><input id="tool-memory-query" maxlength="200" placeholder="A name, concept, or something you saved…"></label><div id="tool-memory-results" class="tool-memory-results"><p class="hint">Enter a word to find matching notes.</p></div>`);dialog.querySelector('input')?.focus();break;
    case 'tool-memory-open':search=dialog.querySelector('#tool-memory-query')?.value||'';closeDialog();view='memory';render();break;
    case 'memory':if(activeCapture()||editing){toast('Finish your recording or save your notes before opening memory.');break;}hudStep=null;hudFlow.menu=null;hudFlow.notice=null;view='memory';render();break;
    case 'example':openSession(EXAMPLE.id);break;
    case 'session':openSession(node.dataset.id);break;
    case 'settings':showSettings();break;
    case 'pairing':showPairing();break;
    case 'pairing-resume':await resumePairedView();break;
    case 'pairing-revoke':await revokePairedViews();break;
    case 'refresh-status':await refreshStatus();showSettings();toast(status.authorizationRequired&&!status.authorized?'Enter your access code to connect.':status.configured?'Configuration found. A real request will test the connection.':status.authorizationRequired?'AI is not configured on the server yet.':'No API key found yet. Run the setup command.');break;
    case 'lock-companion':await lockCompanion();break;
    case 'close-dialog':closeDialog();break;
    case 'new':if(activeCapture())break;if(editing){toast('Save or cancel your notes first.');break;}openDialog('A new meeting',`<p class="dialog-copy">Capture a moment, make sense of it, and keep what matters.</p><form id="meeting-form"><label class="field"><span>Meeting name</span><input name="title" required maxlength="120" placeholder="What are you getting together for?" value=""></label><div class="form-actions"><button class="button primary" type="submit">Create meeting ${icon('arrow')}</button></div></form>`);dialog.querySelector('input')?.focus();break;
    case 'rename':if(liveIsActive())break;openDialog('Rename meeting',`<form id="rename-form"><label class="field"><span>Meeting name</span><input name="title" required maxlength="120" value="${e(current.title)}"></label><div class="form-actions"><button class="button primary" type="submit">Save name</button></div></form>`);break;
    case 'edit-context':if(liveIsActive()){toast('Stop live context before editing notes.');break;}editing=true;editDraft=current.transcript;render();document.querySelector('#context-editor')?.focus();break;
    case 'cancel-edit':editing=false;render();break;
    case 'save-context':await saveContext();break;
    case 'record':await startCapture();break;
    case 'pause':recorder?.pause();break;
    case 'resume':recorder?.resume();break;
    case 'stop':if(recorder?.state==='requesting'){const pending=recording,oldRecorder=recorder;captureSerial++;starting=false;recording=null;await oldRecorder.stop();if(pending)await storage.remove('clips',pending.clip.id);render();}else await recorder?.stop();break;
    case 'mark':await markMoment();break;
    case 'transcribe':await transcribe(node.dataset.id);break;
    case 'quick-context':if(busy||editing)break;current.kind==='example'?exampleAnswer('context'):await ask('What is this conversation about? What do I need to understand right now?','context');break;
    case 'quick-summary':if(busy||editing)break;current.kind==='example'?exampleAnswer('summary'):await ask('Recap this meeting: decisions, actions with explicit owners, and unresolved questions. Distinguish proposals from agreements.','summary');break;
    case 'quick-term':if(busy||editing)break;if(current.kind==='example')exampleAnswer('term');else{question='Explain ';closeDialog();render();const input=document.querySelector('#question');input?.focus();input?.setSelectionRange(question.length,question.length);}break;
    case 'cancel-ask':requestSerial++;abortController?.abort();abortController=null;busy=false;if(liveDraft)liveDraft.state='cancelled';askError='Request cancelled. No new answer was saved.';render();break;
    case 'save-answer':await saveAnswer();break;
    case 'answer-source':sourceDialog([answer?.context,...(answer?.memoryEvidence||[]).map(m=>`Saved ${m.kind}: ${m.title}\n${m.text}`)].filter(Boolean).join('\n\n'));break;
    case 'preview':showPreview();break;
    case 'hud-up':await hudMove(-1);break;
    case 'hud-down':await hudMove(1);break;
    case 'hud-back':hudBack();break;
    case 'hud-choice':{
      if(hudIsWorking()||editing||hudFlow.notice)break;
      const index=Number(node.dataset.index);if(!Number.isSafeInteger(index)||index<0)break;
      if(hudFlow.menu){if(index>=hudFlow.menu.items.length)break;hudFlow.menu.index=index;}else{if(index>=hudChoices.length)break;hudIndex=index;}
      refreshHUD();await hudSelect();break;
    }
    case 'hud-choose':hudIndex=Number(node.dataset.index);await hudSelect();break;
    case 'hud-select':await hudSelect();break;
    case 'hud-details':hudDetails();break;
    case 'hud-undo':await hudUndo();break;
    case 'preview-brief-action':{const record=memories.find(value=>value.id===node.dataset.memoryId),step=record&&nextStepSnapshot(record,node.dataset.itemId,memories);if(step)showNextStepPreview(step);break;}
    case 'new-memory':showMemoryEditor();break;
    case 'toggle-memory':await toggleMemoryEnabled(node.dataset.id);break;
    case 'memory-filter':memoryFilter=node.dataset.filter;render();break;
    case 'cancel-memory-ask':cancelMemoryAsk();render();break;
    case 'repeat-memory-ask':if(memoryAssistant.run){memoryAssistant.query=memoryAssistant.run.question;await askMemory();}break;
    case 'save-memory-answer':await saveMemoryAnswer();break;
    case 'edit-memory':showMemoryEditor(node.dataset.id);break;
    case 'memory-source':sourceDialog(memories.find(m=>m.id===node.dataset.id)?.sourceSnapshot);break;
    case 'delete-memory':{const memory=memories.find(m=>m.id===node.dataset.id);if(!memory)break;openDialog('Forget this memory?',`<p class="dialog-copy">Remove “${e(memory.title)}” and research that used it from this browser. The original meeting will stay.</p><div class="form-actions">${button('close-dialog','Keep it','','small')}${button('confirm-delete-memory','Delete memory','trash','danger',`data-id="${e(memory.id)}"`)}</div>`);break;}
    case 'confirm-delete-memory':{const affected=memoryDeletionIds(memories,node.dataset.id);clearRemovedEvidence(affected);const removed=await storage.deleteMemory(node.dataset.id);await refreshMemoriesAfterDelete(removed);clearRemovedEvidence(removed);personalMemoryChanged();closeDialog();render();toast('Memory and answers that copied it deleted.');break;}
    case 'delete-session':if(activeCapture()||transcribing)break;openDialog('Delete this meeting?',`<p class="dialog-copy">Delete “${e(current.title)}”, its recordings, and any memories saved from it. Download anything you want to keep first.</p><div class="form-actions">${button('close-dialog','Keep meeting','','small')}${button('confirm-delete-session','Delete meeting','trash','danger',`data-id="${e(current.id)}"`)}</div>`);break;
    case 'confirm-delete-session':{if(activeCapture()||transcribing)break;const id=node.dataset.id;if(briefWorkspace.draft?.sessionId===id||current.id===id)resetBriefDraft();if(dependsOnSession(memoryAssistant.run,id)){cancelMemoryAsk();memoryAssistant.run=null;}const removedIds=memories.filter(m=>dependsOnSession(m,id)).flatMap(m=>memoryDeletionIds(memories,m.id));clearRemovedEvidence(removedIds);if(dependsOnSession(research.run,id)||dependsOnSession(research.followup,id))clearResearch();resetQuestion();answerCache.entries.clear();const actuallyRemoved=await storage.deleteSession(id);if(Array.isArray(actuallyRemoved)){removedIds.push(...actuallyRemoved);clearRemovedEvidence(actuallyRemoved);}sessions=sessions.filter(s=>s.id!==id);await refreshMemoriesAfterDelete(removedIds);clips.filter(c=>c.sessionId===id).forEach(c=>{if(urls.has(c.id)){URL.revokeObjectURL(urls.get(c.id));urls.delete(c.id);}});clips=clips.filter(c=>c.sessionId!==id);closeDialog();resetQuestion();answerCache.entries.clear();openSession(EXAMPLE.id);toast('Meeting and its saved material deleted.');break;}
    case 'export':exportMemory();break;
  }
}
document.addEventListener('click',event=>{const node=event.target.closest('[data-action]');if(!node||node.disabled)return;handleAction(node.dataset.action,node).catch(failure);});
document.addEventListener('input',event=>{
  if(event.target.id==='question'){question=event.target.value;refreshMeetingMemoryPreview();}
  if(event.target.id==='memory-question'){memoryAssistant.query=event.target.value;const node=document.querySelector('#memory-query-preview');if(node)node.innerHTML=evidenceHTML(selectMemoryEvidence(memories,memoryAssistant.query),'Will be shared')||'<p class="hint">No matching enabled notes. Try a word from a saved title.</p>';}
  if(event.target.id==='research-question'){research.query=event.target.value;const note=document.querySelector('#research-evidence-note');if(note)note.innerHTML=researchEvidenceNote();}
  if(event.target.id==='tool-memory-query'){const results=relevantMemories(memories,event.target.value);const node=document.querySelector('#tool-memory-results');if(node)node.innerHTML=results.length?results.slice(0,6).map(m=>`<article><strong>${e(m.title)}</strong><p>${e(m.text.slice(0,220))}</p></article>`).join('')+button('tool-memory-open','Open in memory','arrow','small'):'<p class="hint">No matching notes. Try a more specific word.</p>';}
  if(event.target.id==='context-editor')editDraft=event.target.value;
  if(event.target.id==='memory-search'){
    search=event.target.value;const position=event.target.selectionStart;render();const input=document.querySelector('#memory-search');input?.focus();input?.setSelectionRange(position,position);
  }
});
document.addEventListener('change',event=>{
  if(event.target.dataset?.briefInclude){if(!briefWorkspace.draft||briefWorkspace.saving||briefWorkspace.savedId)return;briefWorkspace.draft=reviewBriefItem(briefWorkspace.draft,event.target.dataset.briefInclude,{include:event.target.checked});render();}
  if(event.target.dataset?.briefComplete){const memoryId=event.target.dataset.memoryId,itemId=event.target.dataset.briefComplete,done=event.target.checked;toggleReviewedAction(memoryId,itemId,done).catch(failure);}
  if(event.target.id==='ask-mode')askMode=event.target.value;
  if(event.target.id==='ask-use-memory'){askUseMemory=event.target.checked;refreshMeetingMemoryPreview();}
  if(event.target.id==='memory-kind'){const field=dialog.querySelector('#memory-replacement-field');if(field)field.hidden=event.target.value!=='correction';}
  if(event.target.id==='research-context')research.useContext=event.target.checked;
  if(event.target.id==='research-memory')research.useMemory=event.target.checked;
  if(event.target.id==='research-use-brief-context'){
    research.useOriginContext=event.target.checked;
    const banner=document.querySelector('.brief-research-origin');if(banner)banner.outerHTML=briefResearchComposerHTML({origin:research.briefOrigin,includeQuote:research.useOriginContext,current:!research.briefOrigin||briefOriginIsCurrent(research.briefOrigin,memories),busy:research.busy||briefWorkspace.attaching});
  }
  if(['research-context','research-memory','research-use-brief-context'].includes(event.target.id)){const note=document.querySelector('#research-evidence-note');if(note)note.innerHTML=researchEvidenceNote();}
  if(event.target.id==='preference-detail'){if(!storageReady){toast(storageError);showSettings();return;}const next={...preferences,detail:event.target.value};storage.put('settings',next).then(()=>{preferences=next;toast('Answer preference saved.');}).catch(failure);}
});
document.addEventListener('submit',event=>{
  const form=event.target;if(!['ask-form','memory-ask-form','research-form','calculator-form','meeting-form','rename-form','memory-form','brief-item-form','pairing-form','access-form'].includes(form.id))return;
  event.preventDefault();const data=new FormData(form);
  if(form.dataset.submitting==='true')return;
  if(['meeting-form','rename-form','memory-form','brief-item-form'].includes(form.id)&&!storageReady){toast(storageError||'Local storage is unavailable.');return;}
  form.dataset.submitting='true';
  (async()=>{
    if(form.id==='access-form'){const code=String(data.get('code')||'');const input=form.querySelector('input');if(input)input.value='';await unlockCompanion(code);return;}
    if(form.id==='pairing-form'){await claimPairedView(String(data.get('code')||'').trim());return;}
    if(form.id==='brief-item-form'){
      const patch={text:String(data.get('text')||'').trim(),owner:String(data.get('owner')||'').trim()||null,due:String(data.get('due')||'').trim()||null};
      if(form.dataset.saved==='true')await editReviewedBrief(form.dataset.memoryId,form.dataset.itemId,patch);
      else{if(!briefWorkspace.draft||briefWorkspace.draft.id!==form.dataset.draftId||briefWorkspace.savedId||briefWorkspace.saving)throw new Error('This draft is no longer editable.');briefWorkspace.draft=reviewBriefItem(briefWorkspace.draft,form.dataset.itemId,patch);}
      closeDialog();render();toast('Your edits saved. The original meeting quote stays attached.');return;
    }
    if(form.id==='ask-form'){await ask(question);return;}
    if(form.id==='memory-ask-form'){await askMemory();return;}
    if(form.id==='research-form'){await launchResearch();return;}
    if(form.id==='calculator-form'){const output=dialog.querySelector('#calculator-result');try{const result=await api('/api/tool/calculate',{expression:String(data.get('expression')||'')});if(output?.isConnected)output.innerHTML=`<div class="calculation-answer"><span>${e(result.expression)}</span><strong>${e(result.display)}</strong><small>Calculated locally</small></div>`;}catch(error){if(output?.isConnected)output.innerHTML=`<div class="error-inline" role="alert">${e(error.message)}</div>`;}return;}
    if(form.id==='meeting-form'){const title=String(data.get('title')||'').trim();if(!title)return;await createMeeting(title);closeDialog();return;}
    if(form.id==='rename-form'){const title=String(data.get('title')||'').trim();if(!title)return;current={...current,title};await persistCurrent();closeDialog();render();return;}
    if(form.id==='memory-form'){
      const original=memories.find(m=>m.id===form.dataset.id),title=String(data.get('title')||'').trim(),text=String(data.get('text')||'').trim();
      if(!title||!text)return;
      if(original?.kind==='meeting-brief'){toast('Edit the reviewed items in Follow through.');return;}
      const memory=createMemoryRecord({title,text,kind:String(data.get('kind')||'note'),enabled:data.has('enabled'),replacesId:String(data.get('replacesId')||'')},original,memories);
      await storage.put('memories',memory);if(original)memories=memories.map(m=>m.id===memory.id?memory:m);else memories.unshift(memory);
      personalMemoryChanged();closeDialog();render();toast('Memory saved.');
    }
  })().catch(failure).finally(()=>{form.dataset.submitting='false';});
});
document.addEventListener('keydown',event=>{
  if(event.target.id==='question'&&event.key==='Enter'&&(event.metaKey||event.ctrlKey)){event.preventDefault();ask(question).catch(failure);}
  if(event.target.id==='memory-question'&&event.key==='Enter'&&(event.metaKey||event.ctrlKey)){event.preventDefault();askMemory().catch(failure);}
  if(event.target.id==='research-question'&&event.key==='Enter'&&(event.metaKey||event.ctrlKey)){event.preventDefault();launchResearch().catch(failure);}
});
dialog.addEventListener('cancel',resetDialogState);
dialog.addEventListener('close',()=>{if(dialog.open)return;resetDialogState();const active=document.activeElement;if(!root.contains?.(active)||active?.isConnected===false||active?.disabled||active?.hidden)focusCompanion(dialogReturnFocus);dialogReturnFocus=null;});
window.addEventListener('beforeunload',event=>{if(activeCapture()||clips.some(c=>c.status==='unsaved')||briefWorkspace.draft&&!briefWorkspace.savedId){event.preventDefault();event.returnValue='';}});
window.addEventListener('pagehide',()=>{pairingClient?.stop();briefWorkspace.serial++;briefWorkspace.controller?.abort();memoryAssistant.serial++;memoryAssistant.controller?.abort();liveGeneration++;liveController?.dispose();recorder?.dispose();});
window.addEventListener('pageshow',event=>{if(event.persisted&&storageReady){refreshStatus().then(()=>{try{if((!status.authorizationRequired||status.authorized)&&localStorage.getItem('aster-companion-enabled-v1')==='yes')pairingClient?.start().catch(()=>{});}catch{}}).catch(failure);}});
setInterval(updateTimer,250);

async function init(){
  try{
    lease=await claimWorkspace();
    await storage.openStorage();const recovered=lease.acquired?await storage.recoverClips():0;
    [sessions,clips,memories]=await Promise.all([storage.all('sessions'),storage.all('clips'),storage.all('memories')]);
    const settings=await storage.all('settings');preferences=settings.find(s=>s.id==='preferences')||preferences;
    hudLatestUndo=settings.find(s=>s.id==='last-glasses-undo')||null;
    sessions.sort((a,b)=>b.createdAt.localeCompare(a.createdAt));memories.sort((a,b)=>b.createdAt.localeCompare(a.createdAt));storageReady=lease.acquired;
    if(!lease.acquired)storageError='This workspace is being edited in another tab. Close that tab and reload here to record or save.';
    if(lease.acquired){
      const interrupted=sessions.filter(session=>['active','paused'].includes(session.liveStatus?.state));
      for(const session of interrupted){const updated=await storage.setLiveState(session.id,{state:'interrupted',runId:session.liveStatus.runId,updatedAt:new Date().toISOString()});publishSession(updated);}
    }
    if(sessions.length)current=sessions[0];
    if(recovered)toast('Recovered available audio from an interrupted recording. Check Captured moments.');
  }catch{storageError='Local storage is unavailable. Recording and saving are disabled. Try a regular browser window with storage enabled.';}
  render();await refreshStatus();
  if(storageReady){
    try{pairingClient=new PairingClient({getDisplay:pairedDisplaySnapshot,onCommand:pairedHUDCommand,getToken:()=>status.token,fetchImpl:authorizedFetch,onStatus:state=>{pairingState=state;updatePairingStatus();}});
      if((!status.authorizationRequired||status.authorized)&&localStorage.getItem('aster-companion-enabled-v1')==='yes')pairingClient.start().catch(()=>{});
    }catch{pairingError='This browser cannot keep a pairing connection. Try a regular browser window.';}
  }
  if(!document.activeElement||document.activeElement===document.body)root.querySelector('[data-action="quick-context"]')?.focus({preventScroll:true});
}
init().catch(failure);
