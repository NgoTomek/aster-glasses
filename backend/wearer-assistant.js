const DIRECT_STREAM='https://aster-api-000000000000.europe-west2.run.app/api/device/ask/stream';
const UUID=/^[a-f\d]{8}-[a-f\d]{4}-[1-8][a-f\d]{3}-[89ab][a-f\d]{3}-[a-f\d]{12}$/i;
const bytes=value=>new TextEncoder().encode(value).length;
const e=value=>String(value??'').replace(/[&<>"']/g,char=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[char]));
const message=error=>typeof error?.message==='string'?error.message.slice(0,240):'The connection could not finish. Try again when ready.';

export function deviceStreamEndpoint(value){return value===DIRECT_STREAM?DIRECT_STREAM:null;}

function clipUnicode(value,maximum,byteLimit){
  const original=typeof value==='string'?value:'';let text='',count=0,size=0;
  for(let character of original){
    if(character.length===1&&/[\uD800-\uDFFF]/.test(character))character='\uFFFD';
    if(/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F-\u009F]/.test(character))character=' ';
    const length=bytes(character);if(count>=maximum||size+length>byteLimit)break;
    text+=character;count++;size+=length;
  }
  return {text,clipped:text!==original};
}

/** Exactly one finished turn, bounded for the scoped device API. */
export function assistantFollowUp(result){
  if(!result?.complete||typeof result.question!=='string'||typeof result.answer!=='string')return null;
  const question=clipUnicode(result.question,500,1500),answer=clipUnicode(result.answer,1600,4800),sources=[];
  if(!question.text.trim()||!answer.text.trim())return null;
  for(const source of Array.isArray(result.sources)?result.sources:[]){
    if(sources.length===2)break;
    try{
      if(typeof source?.url!=='string'||!/^https?:\/\//i.test(source.url)||!/^[\x21-\x7E]+$/.test(source.url)||/\\/.test(source.url)||bytes(source.url)>512)continue;
      const url=new URL(source.url);
      if(!['https:','http:'].includes(url.protocol)||!url.hostname||url.username||url.password||bytes(url.href)>512||sources.some(item=>item.url===url.href))continue;
      const title=clipUnicode(typeof source.title==='string'?source.title.replace(/[\u0000-\u001F\u007F-\u009F\u2028\u2029]/g,' ').replace(/\s+/g,' ').trim():'',80,240).text;
      if(!title)continue;sources.push({title,url:url.href});
    }catch{}
  }
  return {followUp:{question:question.text,answer:answer.text,mode:result.mode==='research'?'research':'context',sources},clipped:question.clipped||answer.clipped};
}

export function assistantTextPages(value,limit=150){
  if(typeof value!=='string'||!value)return [''];
  const pages=[];let start=0;
  while(start<value.length){
    let end=Math.min(start+limit,value.length);
    if(end<value.length&&(/[\uD800-\uDBFF]/.test(value[end-1])||value[end-1]==='\r'&&value[end]==='\n'))end--;
    const part=value.slice(start,end),lines=[...part.matchAll(/\r\n|[\r\n\u0085\u2028\u2029]/g)];
    if(lines.length>3)end=start+lines[3].index;
    else if(end<value.length){const space=[...part.matchAll(/\s+/g)].at(-1);if(space&&space.index>limit/2)end=start+space.index+space[0].length;}
    if(end<=start)end=Math.min(start+limit,value.length);
    pages.push(value.slice(start,end));start=end;
  }
  return pages;
}

export function assistantSources(values){
  const result=[];
  for(const source of Array.isArray(values)?values.slice(0,20):[]){
    try{
      if(typeof source?.url!=='string'||source.url.length>2048||/\\/.test(source.url))continue;
      const url=new URL(source.url);
      if(!['https:','http:'].includes(url.protocol)||url.username||url.password||result.some(item=>item.url===url.href))continue;
      result.push({title:typeof source.title==='string'?source.title.slice(0,300):url.hostname,url:url.href,host:url.hostname});
    }catch{}
  }
  return result;
}

export function assistantSavedText(answer,sources=[]){
  return `AI answer saved by you.\n\n${answer}${sources.length?'\n\nSources:\n'+sources.map((source,index)=>`${index+1}. ${source.title}\n${source.url}`).join('\n\n'):''}`;
}

function savedNotes(value){
  if(!Array.isArray(value)||value.length>5)throw new Error('Saved notes could not be read. Try again.');
  return value.map(note=>{
    if(!UUID.test(note?.id)||typeof note.title!=='string'||!note.title||Array.from(note.title).length>120||typeof note.text!=='string'||bytes(note.text)>6000)throw new Error('Saved notes could not be read. Try again.');
    return {id:note.id,title:note.title,text:note.text};
  });
}

/** Bounded SSE parser; a closed or failed stream is never a complete answer. */
export async function assistantEvents(reader,onEvent,signal){
  const decoder=new TextDecoder();let buffer='',size=0,terminal=false;
  const dispatch=frame=>{
    if(frame.length>131072)throw new Error('An answer update was too large.');
    const data=frame.split(/\r?\n/).filter(line=>line.startsWith('data:')).map(line=>line.slice(5).trimStart()).join('\n');
    if(!data||data==='[DONE]')return;
    let event;try{event=JSON.parse(data);}catch{throw new Error('An answer update could not be read.');}
    if(!event||typeof event.type!=='string'||terminal)throw new Error('The answer stream was invalid.');
    onEvent(event);if(['done','error'].includes(event.type))terminal=true;
  };
  try{
    while(true){
      if(signal?.aborted)throw new DOMException('Cancelled','AbortError');
      const {done,value}=await reader.read();if(done){buffer+=decoder.decode();break;}
      size+=value.byteLength;if(size>2*1024*1024)throw new Error('The answer was too large.');
      buffer+=decoder.decode(value,{stream:true});let separator;
      while((separator=/\r?\n\r?\n/.exec(buffer))){dispatch(buffer.slice(0,separator.index));buffer=buffer.slice(separator.index+separator[0].length);}
      if(buffer.length>131072)throw new Error('An answer update was too large.');
    }
    if(buffer.trim())dispatch(buffer);
    if(!terminal)throw new Error('The connection ended before the answer finished. Send again when ready.');
  }catch(error){await reader.cancel?.().catch(()=>{});throw error;}
  finally{reader.releaseLock?.();}
}

export class WearerAssistant {
  #getToken;#fetch;#onChange;#onRevoke;#onCompanion;#onReady;#endpoint;#id;#setTimer;#clearTimer;#generation=0;#requests=new Set();#suspended=false;#returnPhase='home';#returnNotice='';#writing=null;#needsRefresh=false;
  state={phase:'loading',configured:false,enabled:false,mode:'context',question:'',useSaved:false,saved:[],version:0,
    page:0,selected:0,result:null,pendingResult:null,followUp:null,followUpClipped:false,followUpPage:0,notice:'',busy:false,undo:null};
  constructor({getToken,fetchImpl=(...args)=>globalThis.fetch(...args),onChange=()=>{},onRevoke=()=>{},onCompanion=()=>{},onReady=()=>{},
    streamEndpoint=null,idFactory=()=>globalThis.crypto.randomUUID(),clock={setTimeout:(callback,delay)=>globalThis.setTimeout(callback,delay),clearTimeout:handle=>globalThis.clearTimeout(handle)} }={}){
    this.#getToken=getToken;this.#fetch=fetchImpl;this.#onChange=onChange;this.#onRevoke=onRevoke;this.#onCompanion=onCompanion;this.#onReady=onReady;this.#endpoint=deviceStreamEndpoint(streamEndpoint);this.#id=idFactory;
    this.#setTimer=clock.setTimeout.bind(clock);this.#clearTimer=clock.clearTimeout.bind(clock);
  }
  #emit(){this.#onChange(this.state);}
  #current(generation){return generation===this.#generation&&!this.#suspended;}
  #cancel(){
    if(this.#writing){this.#needsRefresh=true;this.state.undo=null;this.#writing=null;}
    this.#generation++;for(const controller of this.#requests)controller.abort();this.#requests.clear();this.state.busy=false;
  }
  #controller(){const controller=new AbortController();this.#requests.add(controller);return controller;}
  async #metadata(controller){
    const {signal}=controller;if(signal.aborted)throw new DOMException('Cancelled','AbortError');
    let timer,onAbort;
    const deadline=new Promise((_,reject)=>{
      onAbort=()=>reject(new DOMException('Cancelled','AbortError'));
      signal.addEventListener('abort',onAbort,{once:true});
      timer=this.#setTimer(()=>{
        reject(new Error('The connection check took too long. Your place is kept. Try again when ready.'));
        controller.abort();
      },12000);
    });
    try{return await Promise.race([this.#request('/api/device/assistant',{signal}),deadline]);}
    finally{if(timer!==undefined)this.#clearTimer(timer);signal.removeEventListener('abort',onAbort);}
  }
  clearSession(){
    this.#cancel();this.#returnPhase='home';this.#returnNotice='';this.#needsRefresh=false;
    Object.assign(this.state,{phase:'loading',enabled:false,configured:false,question:'',mode:'context',useSaved:false,saved:[],version:0,
      result:null,pendingResult:null,followUp:null,followUpClipped:false,followUpPage:0,page:0,selected:0,notice:'',undo:null});
  }
  async #request(path,{body,signal,stream=false}={}){
    const generation=this.#generation,deviceToken=this.#getToken();
    const headers={'X-Aster-Device':deviceToken,...(body?{'Content-Type':'application/json'}:{})};
    const target=stream&&this.#endpoint?this.#endpoint:path;
    const response=await this.#fetch(target,{method:body?'POST':'GET',headers,cache:'no-store',credentials:stream&&this.#endpoint?'omit':'same-origin',
      ...(stream&&this.#endpoint?{mode:'cors',redirect:'error'}:{}),...(body?{body:JSON.stringify(body)}:{}),signal});
    if(!response.ok){
      let data;try{data=await response.json();}catch{}
      const error=Object.assign(new Error(typeof data?.error?.message==='string'?data.error.message.slice(0,240):'The request could not finish. Try again.'),{status:response.status,code:data?.error?.code||data?.code||''});
      if((response.status===401||response.status===403&&error.code!=='assistant_pair_required')&&generation===this.#generation&&!signal?.aborted&&deviceToken===this.#getToken()){this.clearSession();this.#onRevoke();}
      throw error;
    }
    return stream?response:response.json();
  }
  #acceptInfo(info){
    this.state.saved=savedNotes(info.saved);this.state.version=Number.isSafeInteger(info.version)?info.version:this.state.version;
    this.#needsRefresh=false;
    this.state.selected=Math.max(0,Math.min(this.state.selected,this.state.saved.length-1));
    if(this.state.phase==='note'&&!this.state.saved.some(note=>note.id===this.state.noteId)){this.state.phase='saved';this.state.notice='That note is no longer available.';}
    if(this.state.undo&&this.state.undo.version!==this.state.version)this.state.undo=null;
    if(!this.state.saved.length)this.state.useSaved=false;
    if(this.state.result?.saveId)this.state.result.saved=this.state.saved.some(note=>note.id===this.state.result.saveId);
  }
  async load({restore=false}={}){
    if(!restore){this.#returnPhase='home';this.#returnNotice='';}
    else if(!['loading','setup-error','legacy','companion'].includes(this.state.phase)){this.#returnPhase=this.state.phase;this.#returnNotice=this.state.followUp?this.state.notice:'';}
    const previous=this.#returnPhase;
    this.#cancel();this.#suspended=false;const generation=this.#generation,controller=this.#controller();
    this.state.phase='loading';this.state.notice='';this.#emit();
    try{
      const info=await this.#metadata(controller);if(!this.#current(generation))return;
      if(info.enabled!==true||typeof info.configured!=='boolean')throw new Error('Assistant access could not be checked. Try again.');
      this.#acceptInfo(info);this.state.enabled=true;this.state.configured=info.configured;this.state.phase=previous;this.state.notice=this.#returnNotice;
      if(previous==='note'&&!this.state.saved.some(note=>note.id===this.state.noteId)){this.state.phase='saved';this.state.notice='That note is no longer available.';}
    }catch(error){
      if(!this.#current(generation))return;
      this.state.phase=error.code==='assistant_pair_required'?'legacy':'setup-error';this.state.enabled=false;
      if(error.code==='assistant_pair_required'){this.clearSession();this.state.phase='legacy';}
      this.state.notice=error.code==='assistant_pair_required'?'Connect once more to ask, research and save notes directly. Your saved notes stay in the workspace.':message(error);
      if(error.code==='assistant_pair_required')this.#emit();
    }finally{this.#requests.delete(controller);if(this.#current(generation))this.#emit();}
  }
  home(){this.#cancel();this.state.phase='home';this.state.notice='';this.#emit();if(this.#needsRefresh)void this.load({restore:true});}
  compose(mode='context',{preserve=false}={}){
    this.#cancel();this.state.mode=mode==='research'?'research':'context';this.state.phase='compose';this.state.notice='';this.state.page=0;
    if(!preserve){this.state.question='';this.state.useSaved=false;this.state.result=null;this.state.pendingResult=null;this.state.followUp=null;this.state.followUpClipped=false;this.state.followUpPage=0;}
    this.#emit();if(this.#needsRefresh)void this.load({restore:true});
  }
  followUp(){
    if(!this.state.result?.complete||this.state.busy||this.#suspended)return;
    if(!this.state.followUp){
      const reference=assistantFollowUp(this.state.result);if(!reference){this.state.notice='This answer cannot be used as a follow-up reference. Start a new question from Home.';this.#emit();return;}
      this.state.followUp=reference.followUp;this.state.followUpClipped=reference.clipped;
      this.state.question='';this.state.useSaved=false;this.state.mode=this.state.result.mode;
    }
    this.state.followUpPage=this.state.result.readPage??this.state.page;
    this.#cancel();this.state.phase='compose';this.state.notice='';this.#emit();
  }
  returnAnswer(){
    if(!this.state.result?.complete)return;
    this.#cancel();this.state.phase='answer';this.state.page=this.state.result.readPage??0;this.#emit();if(this.#needsRefresh)void this.load({restore:true});
  }
  #interrupted(notice){
    this.state.phase=this.state.followUp&&this.state.result?.complete?'answer':'compose';
    if(this.state.phase==='answer')this.state.page=this.state.followUpPage;
    if(this.state.pendingResult)this.state.pendingResult.complete=false;
    this.state.notice=notice;this.state.busy=false;
  }
  setQuestion(value){if(this.state.phase!=='compose')return;const original=String(value),text=original.slice(0,2000);this.state.question=/[\uD800-\uDBFF]$/.test(text)&&/[\uDC00-\uDFFF]/.test(original[2000]||'')?text.slice(0,-1):text;this.#emit();}
  setUseSaved(value){this.state.useSaved=value===true&&this.state.saved.length>0;this.#emit();}
  setWebSearch(value){if(this.state.phase!=='compose'||!this.state.followUp)return;this.state.mode=value===true?'research':'context';this.#emit();}
  back(){
    if(['compose','working'].includes(this.state.phase)&&this.state.followUp&&this.state.result?.complete){const working=this.state.phase==='working';this.#cancel();this.#interrupted(working?'Cancelled. Your follow-up draft is kept.':'Your follow-up draft is kept.');this.#emit();}
    else if(this.state.phase==='working')this.compose(this.state.mode,{preserve:true});else this.home();
  }
  async ask(){
    if(this.state.phase!=='compose'||this.state.busy||this.#suspended)return;
    const question=this.state.question.trim();if(!question||question.length>2000)return;
    if(/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F-\u009F]/.test(question)||Array.from(question).some(character=>character.length===1&&/[\uD800-\uDFFF]/.test(character))){this.state.notice='Remove unsupported characters from your question, then send again.';this.#emit();return;}
    if(!this.state.configured){this.state.notice='The AI connection is not ready. Saved notes still work.';this.#emit();return;}
    this.#cancel();const generation=this.#generation,controller=this.#controller();
    const mode=this.state.mode,useSaved=this.state.useSaved;
    const result={question,mode,answer:'',sources:[],complete:false,saved:false,saveId:null,savePayload:null};
    this.state.pendingResult=result;this.state.busy=true;this.state.phase='working';this.state.notice=mode==='research'?'Checking web sources…':'Thinking…';this.#emit();
    try{
      const body={mode,question,speed:'quick',useSaved,...(this.state.followUp?{followUp:this.state.followUp}:{})};
      if(bytes(JSON.stringify(body))>16384)throw new Error('This question and reference are too large. Shorten your question and send again.');
      const response=await this.#request('/api/device/ask/stream',{body,signal:controller.signal,stream:true});
      if(!this.#current(generation))return;
      if(!response.headers.get('Content-Type')?.includes('text/event-stream')||!response.body)throw new Error('This connection could not stream the answer. Try again.');
      let done=null;
      await assistantEvents(response.body.getReader(),event=>{
        if(!this.#current(generation))return;
        if(event.type==='status')this.state.notice=typeof event.message==='string'?event.message.slice(0,160):'Working…';
        if(event.type==='delta'){if(typeof event.text!=='string'||result.answer.length+event.text.length>100000)throw new Error('The answer was too large.');result.answer+=event.text;}
        if(event.type==='done')done=event;
        if(event.type==='error')throw new Error(event.error?.message||'The answer did not finish. Send again when ready.');
        this.#emit();
      },controller.signal);
      if(!this.#current(generation))return;
      if(!done||typeof done.answer!=='string'||!done.answer.trim()||done.answer.length>100000)throw new Error('The answer did not finish. Send again when ready.');
      result.answer=done.answer;result.sources=assistantSources(done.sources);result.complete=true;
      result.readPage=0;this.state.result=result;this.state.pendingResult=null;this.state.followUp=null;this.state.followUpClipped=false;this.state.followUpPage=0;
      this.state.phase='answer';this.state.page=0;this.state.notice='';this.state.busy=false;this.#emit();this.#onReady();
    }catch(error){
      if(!this.#current(generation))return;
      this.#interrupted(error.name==='AbortError'?'Cancelled. Your question is kept.':message(error));this.#emit();
    }finally{this.#requests.delete(controller);}
  }
  answerPages(){
    const result=this.state.result;if(!result?.complete)return [];
    const pages=assistantTextPages(result.answer).map(copy=>({label:result.mode==='research'?'Research':'Answer',copy}));
    for(const [index,source] of result.sources.entries())for(const copy of assistantTextPages(`${source.title}\n${source.host}`))pages.push({label:`Source ${index+1}`,copy,url:source.url});
    return pages;
  }
  notePages(){const note=this.state.saved.find(note=>note.id===this.state.noteId);return note?[...assistantTextPages(note.title).map(copy=>({label:'Saved note',copy})),...assistantTextPages(note.text).map(copy=>({label:'Saved note',copy}))]:[];}
  move(direction){
    if(this.state.busy)return;
    const maximum=this.state.phase==='saved'?Math.max(0,this.state.saved.length-1):(this.state.phase==='note'?this.notePages():this.answerPages()).length-1;
    const key=this.state.phase==='saved'?'selected':'page';this.state[key]=Math.max(0,Math.min(maximum,this.state[key]+direction));if(this.state.phase==='answer'&&this.state.result)this.state.result.readPage=this.state.page;this.#emit();
  }
  async showSaved(){this.#cancel();this.state.phase='saved';this.state.selected=0;this.state.page=0;await this.load({restore:true});}
  readNote(){if(!this.state.saved[this.state.selected])return;this.state.noteId=this.state.saved[this.state.selected].id;this.state.phase='note';this.state.page=0;this.state.notice='';this.#emit();}
  companion(){this.#cancel();this.state.phase='companion';this.#onCompanion();}
  saveReason(){
    if(this.#needsRefresh)return 'Check Saved before changing notes again.';
    if(!this.state.result?.complete)return 'Only a finished answer can be saved.';
    if(this.state.result.saved)return 'Saved.';
    if(this.state.saved.length>=5)return 'Saved is full (5 notes). Delete a note to keep this answer.';
    if(bytes(assistantSavedText(this.state.result.answer,this.state.result.sources))>6000)return 'This answer is too long to save (6 KB limit). Its full text remains readable here.';
    return '';
  }
  async save(){
    if(this.state.phase!=='answer'||this.state.busy||this.saveReason()||this.#suspended)return;
    const result=this.state.result;
    result.saveId ||= this.#id();
    result.savePayload ||= {requestId:result.saveId,title:Array.from(result.question).slice(0,80).join(''),text:assistantSavedText(result.answer,result.sources)};
    await this.#write('/api/device/assistant/save',result.savePayload,info=>{
      this.#acceptInfo(info);result.saved=this.state.saved.some(note=>note.id===result.saveId);
      if(!result.saved)throw new Error('This save was not kept. Ask again or choose a new Save after Undo.');
      this.state.undo={kind:'save',id:result.saveId,version:this.state.version};this.state.notice='Answer saved. Undo is available.';
    });
  }
  async deleteNote(){
    const note=this.state.saved.find(note=>note.id===this.state.noteId);if(this.state.phase!=='note'||!note||this.state.busy||this.#suspended||this.#needsRefresh)return;
    await this.#write('/api/device/assistant/delete',{id:note.id},info=>{
      this.#acceptInfo(info);this.state.undo={kind:'delete',id:note.id,version:this.state.version};this.state.selected=Math.min(this.state.selected,Math.max(0,this.state.saved.length-1));this.state.phase='saved';this.state.notice='Note deleted. Undo is available.';
    });
  }
  async undo(){
    const receipt=this.state.undo;if(!receipt||this.state.busy||this.#suspended||this.#needsRefresh)return;
    await this.#write(receipt.kind==='delete'?'/api/device/assistant/restore':'/api/device/assistant/delete',{id:receipt.id},info=>{
      this.#acceptInfo(info);this.state.undo=null;this.state.notice='Undone.';
      if(receipt.kind==='save'&&this.state.result?.saveId===receipt.id){this.state.result.saved=false;this.state.result.saveId=null;this.state.result.savePayload=null;}
    });
  }
  async #write(path,body,apply){
    const generation=this.#generation,controller=this.#controller();this.#writing=controller;this.state.busy=true;this.state.notice='Saving your change…';this.#emit();
    let failure='';
    try{const info=await this.#request(path,{body,signal:controller.signal});if(this.#current(generation))apply(info);}
    catch(error){if(this.#current(generation)){failure=error.name==='AbortError'?'The change may still finish. Check Saved before trying again.':message(error);this.state.notice=failure;this.state.undo=null;this.#needsRefresh=true;}}
    finally{this.#requests.delete(controller);if(this.#writing===controller)this.#writing=null;if(this.#current(generation)){this.state.busy=false;this.#emit();}}
    if(failure&&this.#current(generation)){await this.load({restore:true});if(!['loading','legacy','setup-error'].includes(this.state.phase)){this.state.notice=failure;this.#emit();}}
  }
  suspend(){
    this.#cancel();this.#suspended=true;
    if(this.state.phase==='working')this.#interrupted('The display paused before the answer finished. Send again when ready.');
  }
  resume(){return this.load({restore:true});}
}

export function assistantView(assistant){
  const state=assistant.state,button=(id,label,action,primary=false)=>({id,label,action,primary});
  let label='',title='',copy='',position='',controls=[],focus='assistant-main';
  if(state.phase==='home'){
    label='Your assistant';title='What do you need?';focus=state.configured?'assistant-ask':'assistant-saved';
    controls=[...(state.configured?[button('assistant-ask','Ask Aster','ask',true),button('assistant-research','Research','research')]:[]),button('assistant-saved','Saved','saved'),button('assistant-companion','Companion view','companion')];
    if(state.result?.complete)controls.push(button('assistant-return','Return to answer','return-answer'));
    if(!state.configured)copy='AI setup is not ready. Your saved notes are available.';
  }else if(state.phase==='loading'){label='Your assistant';copy='Checking your private connection…';controls=[];focus='quiet';}
  else if(state.phase==='legacy'||state.phase==='setup-error'){
    label='Your assistant';copy=state.notice;controls=[button('assistant-main',state.phase==='legacy'?'New connection':'Try again',state.phase==='legacy'?'reconnect':'retry',true),button('assistant-companion','Companion view','companion')];
  }else if(state.phase==='working'){
    label=state.followUp?'Follow up':state.mode==='research'?'Research':'Ask Aster';copy=state.pendingResult?.answer?assistantTextPages(state.pendingResult.answer)[0]:state.notice;controls=[button('assistant-main',state.followUp?'Back to answer':'Cancel','cancel',true)];
  }else if(state.phase==='saved'){
    label=state.saved.length?`Saved · ${state.selected+1} of ${state.saved.length}`:'Saved';copy=state.saved.length?assistantTextPages(state.saved[state.selected]?.title||'Saved note',100)[0]:'No saved notes yet. Keep a useful answer with Save answer.';
    controls=[...(state.selected>0?[button('assistant-previous','‹','previous')]:[]),...(state.saved.length?[button('assistant-main','Read note','read',true)]:[]),...(state.selected<state.saved.length-1?[button('assistant-next','›','next')]:[]),button('assistant-home','Home','home',!state.saved.length)];
    if(!state.saved.length)focus='assistant-home';
  }else if(['answer','note'].includes(state.phase)){
    const pages=state.phase==='answer'?assistant.answerPages():assistant.notePages();state.page=Math.max(0,Math.min(state.page,pages.length-1));
    const page=pages[state.page]||{label:'Saved note',copy:'This note is no longer available.'};label=page.label;copy=page.copy;position=`${state.page+1} / ${pages.length}`;
    controls=[...(state.page>0?[button('assistant-previous','‹','previous')]:[]),button('assistant-main',state.page<pages.length-1?'Next':state.phase==='answer'?state.followUp?'Resume follow-up':'Follow up':'Saved',state.page<pages.length-1?'next':state.phase==='answer'?'follow-up':'saved',true),
      ...(state.phase==='answer'&&!assistant.saveReason()?[button('assistant-save','Save answer','save')]:state.phase==='note'?[button('assistant-delete','Delete note','delete')]:[]),button('assistant-home','Home','home')];
    if(state.phase==='answer'&&state.page<pages.length-1&&controls.length<5)controls.push(button('assistant-follow-up',state.followUp?'Resume follow-up':'Follow up','follow-up'));
  }
  if(state.undo&&!['working','loading','compose','legacy','setup-error'].includes(state.phase)&&controls.length<5)controls.push(button('assistant-undo','Undo','undo'));
  return {phase:state.phase,label,title,copy,position,controls,focus,notice:state.phase==='answer'?(state.notice||assistant.saveReason()):state.phase==='saved'||state.phase==='note'?state.notice:'',busy:state.busy};
}

export function assistantViewHTML(view){
  return `<div class="assistant-card"><p id="assistant-label" class="card-label">${e(view.label)}</p>${view.title?`<h1 class="assistant-title">${e(view.title)}</h1>`:''}<p id="assistant-copy" class="card-copy">${e(view.copy)}</p></div><footer class="assistant-bottom"><p id="assistant-notice" class="assistant-notice" role="status">${e(view.notice)}</p><p id="assistant-position" class="position">${e(view.position)}</p><div class="assistant-controls ${view.phase==='home'?'assistant-home-controls':''}">${view.controls.map(control=>`<button id="${control.id}" type="button" data-assistant-action="${control.action}"${control.primary?' class="primary-command"':''}${view.busy&&!['cancel','home'].includes(control.action)?' disabled':''}>${e(control.label)}</button>`).join('')}</div></footer>`;
}
