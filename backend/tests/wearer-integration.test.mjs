import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import {readFile} from 'node:fs/promises';
import * as core from '../glasses-core.js';
import * as assistantCore from '../wearer-assistant.js';
const source=(await readFile(new URL('../glasses.js',import.meta.url),'utf8')).replace(/^import .*;\n/gm,'');
const html=await readFile(new URL('../glasses.html',import.meta.url),'utf8');
const token='d'.repeat(64),id='12345678-1234-4234-8234-123456789001';
const response=(body,status=200)=>new Response(JSON.stringify(body),{status,headers:{'Content-Type':'application/json'}});
const info={enabled:true,configured:true,saved:[],limit:5,version:0};
const done=()=>new Response('data: {"type":"done","answer":"A complete answer"}\n\n',{headers:{'Content-Type':'text/event-stream'}});
const flush=async()=>{for(let i=0;i<8;i++)await new Promise(resolve=>setImmediate(resolve));};
async function client(handler=(path)=>path.includes('ask')?done():response(info),initialToken=token,{navigator}={}){
  const elements=new Map(),calls=[],timers=new Map(),documentEvents=new Map(),windowEvents=new Map(),saved=new Map(initialToken?[['aster-device-v1',initialToken]]:[]),session=new Map();let timer=0,hiddenTransitions=0;
  const document={hidden:false,activeElement:null,body:{id:'body'},getElementById:id=>elements.get(id),addEventListener:(name,fn)=>documentEvents.set(name,fn),
    querySelector:selector=>selector==='.glass'?elements.get('glass'):selector==='.glass-bottom'?elements.get('bottom'):null,
    querySelectorAll:()=>['previous','select','next','details','undo'].map(id=>elements.get(id))};document.activeElement=document.body;
  const create=(id,tag='div',markup='',parent=null)=>{
    let hidden=markup.includes(' hidden'),inner='';const listeners=new Map(),classes=new Set();
    const node={id,tagName:tag.toUpperCase(),disabled:markup.includes(' disabled'),dataset:{},value:'',checked:false,parent,listeners,textContent:'',attributes:{},
      addEventListener:(name,fn)=>listeners.set(name,fn),setAttribute(name,value){this.attributes[name]=value;},getAttribute(name){return this.attributes[name];},
      focus(){document.activeElement=this;},closest(){return this.dataset.assistantAction?this:null;},
      classList:{toggle:(name,on)=>on?classes.add(name):classes.delete(name),add:name=>classes.add(name),remove:name=>classes.delete(name)}};
    Object.defineProperty(node,'hidden',{get:()=>hidden,set:value=>{if(id==='assistant'&&value!==hidden)hiddenTransitions++;if(value&&!hidden){for(let active=document.activeElement;active;active=active.parent)if(active===node){document.activeElement=document.body;break;}}hidden=value;}});
    Object.defineProperty(node,'innerHTML',{get:()=>inner,set:value=>{inner=value;for(const [key,child] of elements)if(child.parent===node)elements.delete(key);for(const match of value.matchAll(/<(\w+)([^>]*\bid="([^"]+)"[^>]*)>/g))create(match[3],match[1],match[2],node);}});
    const action=/data-assistant-action="([^"]+)"/.exec(markup);if(action)node.dataset.assistantAction=action[1];elements.set(id,node);return node;
  };
  create('glass');create('bottom');for(const match of html.matchAll(/<(\w+)([^>]*\bid="([^"]+)"[^>]*)>/g))create(match[3],match[1],match[2]);
  for(const id of ['assistant-body','assistant-form'])elements.get(id).parent=elements.get('assistant');
  for(const id of ['assistant-question','assistant-web-search','assistant-use-saved','assistant-send','assistant-compose-home'])elements.get(id).parent=elements.get('assistant-form');
  elements.get('assistant-options').parent=elements.get('assistant-form');
  for(const [field,label] of [['assistant-web-search','assistant-web-toggle'],['assistant-use-saved','assistant-saved-toggle']]){elements.get(field).parent=elements.get(label);elements.get(label).parent=elements.get('assistant-options');}
  for(const id of ['approve','reject','refresh-code','retry'])elements.get(id).parent=elements.get('pairing');
  for(const id of ['previous','select','next','details','undo','companion-home'])elements.get(id).parent=elements.get('bottom');
  const visible=node=>{for(let current=node;current;current=current.parent)if(current.hidden)return false;return true;};
  for(const [id,command] of Object.entries({previous:'up',select:'select',next:'down',details:'details',undo:'undo'}))elements.get(id).dataset.command=command;
  const entries=[null];let position=0;const history={get state(){return entries[position];},pushState(state){entries.splice(position+1);entries.push(state);position++;},back(){if(position){position--;windowEvents.get('popstate')?.({state:this.state});}}};
  const sandbox={...core,...assistantCore,document,AbortController,crypto:{randomUUID:()=>id},Date,initInputDebug:()=>({dispose(){}}),
    localStorage:{getItem:key=>saved.get(key)||null,setItem:(key,value)=>saved.set(key,value),removeItem:key=>saved.delete(key)},sessionStorage:{getItem:key=>session.get(key)||null,setItem:(key,value)=>session.set(key,value),removeItem:key=>session.delete(key)},
    setTimeout:(fn,delay)=>{const key=++timer;timers.set(key,{fn,delay});return key;},clearTimeout:key=>timers.delete(key),window:{history,...(navigator?{navigator}:{}),addEventListener:(name,fn)=>windowEvents.set(name,fn)},
    fetch:async(path,options)=>{calls.push({path,options});return handler(path,options,calls);}};
  vm.runInNewContext(`${source}\nglobalThis.inspect=()=>({assistant:assistant.state,assistantMode,composing,token});`,sandbox);await flush();
  return {elements,calls,timers,saved,document,documentEvents,windowEvents,history,entries,inspect:sandbox.inspect,disconnect:sandbox.disconnect,hiddenTransitions:()=>hiddenTransitions,flush,
    focusStops:()=>[...elements.values()].filter(node=>['BUTTON','INPUT','TEXTAREA'].includes(node.tagName)&&!node.disabled&&visible(node)).map(node=>node.id),
    async action(action){const node=[...elements.values()].find(node=>node.dataset.assistantAction===action&&!node.disabled&&visible(node));assert.ok(node,action);elements.get('assistant').listeners.get('click')({target:node,detail:0});await flush();},
    async event(id,name,extras={}){elements.get(id).listeners.get(name)({preventDefault(){},...extras});await flush();},
    async click(id){elements.get(id).listeners.get('click')({detail:0});await flush();}};
}

test('paired launch is the independent assistant Home and does not schedule mirror polling',async()=>{
  const ui=await client();assert.equal(ui.inspect().assistant.phase,'home');assert.equal(ui.document.activeElement.id,'assistant-ask');assert.deepEqual(ui.calls.map(call=>call.path),['/api/device/assistant']);assert.equal(ui.timers.size,0);assert.equal(ui.elements.get('card').hidden,true);assert.equal(ui.elements.get('assistant').hidden,false);
});

test('committed input keeps native textarea identity and focus, with no ancestor hide or automatic submit',async()=>{
  const ui=await client();await ui.action('ask');const question=ui.elements.get('assistant-question'),transitions=ui.hiddenTransitions();assert.equal(ui.document.activeElement,question);
  for(const text of ['First','First committed','Another committed']){question.value=text;await ui.event('assistant-question','input');assert.equal(ui.document.activeElement,question);assert.equal(ui.elements.get('assistant-question'),question);assert.equal(ui.hiddenTransitions(),transitions);}
  await ui.event('assistant-question','change');assert.equal(ui.calls.length,1);assert.equal(ui.inspect().assistant.question,'Another committed');assert.equal(ui.elements.get('assistant-send').disabled,false);assert.ok(!question.listeners.has('keydown'));
  await ui.event('assistant-form','submit');assert.equal(ui.calls.filter(call=>call.path.includes('/ask')).length,1);assert.equal(ui.inspect().assistant.phase,'answer');assert.equal(ui.document.activeElement.id,'assistant-main');
});

test('IME completion is explicit, and dismissal on hide restores committed draft without trapping future input',async()=>{
  const ui=await client();await ui.action('ask');const question=ui.elements.get('assistant-question');question.value='Committed';await ui.event('assistant-question','input');await ui.event('assistant-question','compositionstart');question.value='Uncommitted';await ui.event('assistant-question','input',{isComposing:true});await ui.event('assistant-form','submit',{isComposing:true});assert.equal(ui.calls.length,1);
  ui.document.hidden=true;ui.documentEvents.get('visibilitychange')();await flush();assert.equal(ui.inspect().composing,false);ui.document.hidden=false;ui.documentEvents.get('visibilitychange')();await flush();assert.equal(question.value,'Committed');assert.equal(ui.document.activeElement,question);
  question.value='New committed';await ui.event('assistant-question','input');await ui.event('assistant-form','submit');assert.equal(ui.inspect().assistant.phase,'answer');assert.equal(JSON.parse(ui.calls.at(-1).options.body).question,'New committed');
});

test('Back uses one managed history entry and a fresh Home Ask clears the previous draft',async()=>{
  const ui=await client();await ui.action('ask');ui.elements.get('assistant-question').value='Keep draft';await ui.event('assistant-question','input');assert.equal(ui.entries.length,2);ui.history.back();await flush();assert.equal(ui.inspect().assistant.phase,'home');assert.equal(ui.document.activeElement.id,'assistant-ask');await ui.action('ask');assert.equal(ui.entries.length,2);assert.equal(ui.elements.get('assistant-question').value,'');
});

test('explicit Companion view starts relay and Back returns to standalone scope checking',async()=>{
  const ui=await client(path=>path.includes('/state')?response({status:'offline',version:1,display:{kind:'idle',copy:'Waiting',page:0,total:1}}):response(info));await ui.action('companion');assert.equal(ui.inspect().assistantMode,false);assert.equal(ui.timers.size,1);assert.equal(ui.elements.get('assistant').hidden,true);ui.history.back();await flush();assert.equal(ui.inspect().assistantMode,true);assert.equal(ui.inspect().assistant.phase,'home');assert.equal(ui.timers.size,0);assert.equal(ui.calls.at(-1).path,'/api/device/assistant');
});

test('pending note mutation focuses Quiet while Home remains deliberately reachable',async()=>{
  let resolve;const ui=await client(path=>path.endsWith('/save')?new Promise(ok=>{resolve=ok;}):path.includes('/ask')?done():response(info));await ui.action('ask');ui.elements.get('assistant-question').value='Question';await ui.event('assistant-question','input');await ui.event('assistant-form','submit');await ui.action('save');assert.equal(ui.document.activeElement.id,'quiet');assert.equal(ui.elements.get('assistant-home').disabled,false);
  resolve(response({...info,id,saved:[{id,title:'Question',text:'Saved'}],version:1}));await flush();assert.equal(ui.inspect().assistant.result.saved,true);assert.equal(ui.document.activeElement.id,'assistant-main');
});

test('fresh assistant approval states the scope and opens Home without a companion state poll',async()=>{
  const secret='p'.repeat(64);const ui=await client(path=>path==='/api/pair/start'?response({code:'012345',secret,expiresIn:60}):path==='/api/pair/poll'?response({status:'awaitingApproval',assistant:true,expiresIn:59}):path==='/api/pair/approve'?response({status:'paired',deviceToken:token,assistant:true}):response(info),null);
  const scheduled=[...ui.timers.entries()].sort((a,b)=>a[1].delay-b[1].delay)[0];ui.timers.delete(scheduled[0]);scheduled[1].fn();await flush();assert.match(ui.elements.get('pair-heading').textContent,/Approve assistant/);assert.match(ui.elements.get('pair-copy').textContent,/answer, research and save/);await ui.click('approve');assert.equal(ui.inspect().assistant.phase,'home');assert.equal(ui.saved.get('aster-device-v1'),token);assert.ok(ui.calls.every(call=>!call.path.includes('/api/device/state')));
});

async function complete(ui,question='Original question'){
  await ui.action('ask');ui.elements.get('assistant-question').value=question;await ui.event('assistant-question','input');await ui.event('assistant-form','submit');
}

test('early-page Follow up uses the native composer, disclosure and explicit Send while Back preserves its page',async()=>{
  const previous='Original answer '.repeat(30);let asks=0;const ui=await client(path=>path.includes('/ask')?++asks===1?new Response(`data: ${JSON.stringify({type:'done',answer:previous})}\n\n`,{headers:{'Content-Type':'text/event-stream'}}):done():response(info));
  await complete(ui);await ui.action('next');const page=ui.inspect().assistant.page,result=ui.inspect().assistant.result;assert.equal(page,1);await ui.action('follow-up');assert.equal(ui.document.activeElement.id,'assistant-question');assert.equal(ui.elements.get('assistant-context-notice').textContent,'Includes your last question and answer.');assert.equal(ui.elements.get('assistant-compose-home').textContent,'Back to answer');
  ui.elements.get('assistant-question').value='Why?';await ui.event('assistant-question','input');await ui.event('assistant-question','change');assert.equal(asks,1);ui.history.back();await flush();assert.equal(ui.inspect().assistant.phase,'answer');assert.equal(ui.inspect().assistant.page,page);assert.equal(ui.inspect().assistant.result,result);
  await ui.action('follow-up');assert.equal(ui.elements.get('assistant-question').value,'Why?');await ui.event('assistant-form','submit');const payload=JSON.parse(ui.calls.at(-1).options.body);assert.equal(payload.followUp.question,'Original question');assert.equal(payload.followUp.answer,previous);assert.equal(payload.question,'Why?');assert.equal(ui.inspect().assistant.result.question,'Why?');assert.equal(ui.inspect().assistant.page,0);assert.equal(ui.entries.length,2);
});

test('partial follow-up streams are separate, Cancel restores the completed card, and late completion cannot replace it',async()=>{
  let asks=0,resolve;const ui=await client(path=>path.includes('/ask')?++asks===1?done():new Promise(ok=>{resolve=ok;}):response(info));await complete(ui);const result=ui.inspect().assistant.result;await ui.action('follow-up');ui.elements.get('assistant-question').value='Explain';await ui.event('assistant-question','input');await ui.event('assistant-form','submit');assert.equal(ui.inspect().assistant.phase,'working');assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.elements.get('assistant-main').dataset.assistantAction,'cancel');assert.equal(ui.elements.get('assistant-save'),undefined);
  await ui.action('cancel');assert.equal(ui.inspect().assistant.phase,'answer');assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.inspect().assistant.question,'Explain');resolve(new Response('data: {"type":"done","answer":"Late replacement"}\n\n',{headers:{'Content-Type':'text/event-stream'}}));await flush();assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.inspect().assistant.pendingResult.complete,false);assert.equal(asks,2);
});

test('Quiet and interrupted native composition preserve committed follow-up and resume without an automatic send',async()=>{
  const ui=await client();await complete(ui);const result=ui.inspect().assistant.result;await ui.action('follow-up');const question=ui.elements.get('assistant-question');question.value='Committed follow-up';await ui.event('assistant-question','input');await ui.event('assistant-question','compositionstart');question.value='Interim native text';await ui.event('assistant-question','input',{isComposing:true});await ui.click('quiet');await ui.click('quiet');assert.equal(question.value,'Committed follow-up');assert.equal(ui.document.activeElement,question);assert.equal(ui.inspect().composing,false);assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.calls.filter(call=>call.path.includes('/ask')).length,1);
  ui.document.hidden=true;ui.documentEvents.get('visibilitychange')();await flush();ui.document.hidden=false;ui.documentEvents.get('visibilitychange')();await flush();assert.equal(question.value,'Committed follow-up');assert.equal(ui.inspect().assistant.phase,'compose');assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.calls.at(-1).path,'/api/device/assistant');await ui.event('assistant-form','submit');assert.equal(ui.calls.filter(call=>call.path.includes('/ask')).length,2);
});

test('Home Return to answer has at most six focus stops, and a new Home Research clears conversation and opt-in',async()=>{
  const ui=await client();await complete(ui);await ui.action('follow-up');ui.elements.get('assistant-question').value='Draft';await ui.event('assistant-question','input');ui.history.back();await flush();await ui.action('home');assert.ok([...ui.elements.values()].filter(node=>node.dataset.assistantAction&&node.parent===ui.elements.get('assistant-body')&&!node.disabled).length+1<=6);await ui.action('return-answer');assert.equal(ui.inspect().assistant.phase,'answer');await ui.action('follow-up');assert.equal(ui.elements.get('assistant-question').value,'Draft');ui.history.back();await flush();await ui.action('home');await ui.action('research');assert.equal(ui.elements.get('assistant-question').value,'');assert.equal(ui.inspect().assistant.result,null);assert.equal(ui.inspect().assistant.followUp,null);assert.equal(ui.inspect().assistant.useSaved,false);assert.equal(ui.elements.get('assistant-context-notice').textContent,'');
});

test('explicit disconnect clears conversation, committed draft, context, pending stream, Saved and Undo',async()=>{
  const ui=await client();await complete(ui);await ui.action('follow-up');ui.elements.get('assistant-question').value='Private draft';await ui.event('assistant-question','input');ui.inspect().assistant.undo={kind:'save',id,version:0};ui.inspect().assistant.saved=[{id,title:'Private note',text:'Private text'}];ui.disconnect();await flush();assert.equal(ui.inspect().token,null);assert.equal(ui.saved.has('aster-device-v1'),false);assert.equal(ui.elements.get('paired').hidden,true);for(const key of ['result','pendingResult','followUp','undo'])assert.equal(ui.inspect().assistant[key],null);assert.equal(ui.inspect().assistant.question,'');assert.equal(ui.inspect().assistant.saved.length,0);
});

test('legacy scope visibly offers a new connection and never strands the screen on checking',async()=>{
  const ui=await client(()=>response({error:{code:'assistant_pair_required'}},403));assert.equal(ui.elements.get('connection').textContent,'New connection needed');assert.equal(ui.elements.get('assistant-main').dataset.assistantAction,'reconnect');await ui.action('reconnect');assert.equal(ui.inspect().token,null);assert.equal(ui.elements.get('pairing').hidden,false);
});

test('an excerpted preceding turn is disclosed without adding composer focus stops',async()=>{
  const ui=await client(path=>path.includes('/ask')?new Response(`data: ${JSON.stringify({type:'done',answer:'🌱'.repeat(2000)})}\n\n`,{headers:{'Content-Type':'text/event-stream'}}):response(info));await complete(ui);await ui.action('follow-up');assert.equal(ui.elements.get('assistant-context-notice').textContent,'Includes excerpts of your last question and answer.');assert.equal(ui.document.activeElement.id,'assistant-question');assert.equal(ui.elements.get('assistant-send').textContent,'Send follow-up');assert.equal(ui.inspect().assistant.followUp.answer,'🌱'.repeat(1200));
});

test('approval retires its scheduled pairing poll and a queued stale callback cannot reset a completed answer',async()=>{
  const secret='p'.repeat(64);const ui=await client(path=>path==='/api/pair/start'?response({code:'012345',secret,expiresIn:60}):path==='/api/pair/poll'?response({status:'awaitingApproval',assistant:true,expiresIn:59}):path==='/api/pair/approve'?response({status:'paired',deviceToken:token,assistant:true}):path.includes('/ask')?done():response(info),null);
  const first=[...ui.timers.entries()].sort((a,b)=>a[1].delay-b[1].delay)[0];ui.timers.delete(first[0]);first[1].fn();await flush();
  const pendingPoll=[...ui.timers.entries()].find(([,timer])=>timer.delay===2000);assert.ok(pendingPoll,'Pairing awaits approval while polling');
  await ui.click('approve');assert.equal(ui.timers.has(pendingPoll[0]),false);assert.equal(ui.inspect().assistant.phase,'home');await complete(ui);const result=ui.inspect().assistant.result;
  pendingPoll[1].fn();await flush();assert.equal(ui.inspect().assistant.phase,'answer');assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.calls.filter(call=>call.path==='/api/device/assistant').length,1);assert.equal(ui.calls.filter(call=>call.path.includes('/ask')).length,1);assert.ok(ui.elements.get('assistant-save'));
});

test('native follow-up web choice retains checkbox focus and textarea identity, and submits only on explicit Send',async()=>{
  const note={id,title:'Saved note',text:'Explicit context'};const ui=await client(path=>path.includes('/ask')?done():response({...info,saved:[note]}));await ui.action('ask');assert.equal(ui.elements.get('assistant-web-toggle').hidden,true);await ui.action('home');await complete(ui);await ui.action('follow-up');
  const question=ui.elements.get('assistant-question'),web=ui.elements.get('assistant-web-search'),transitions=ui.hiddenTransitions();assert.equal(ui.elements.get('assistant-web-toggle').hidden,false);assert.equal(web.checked,false);assert.equal(ui.elements.get('assistant-saved-toggle').hidden,false);assert.equal(ui.elements.get('assistant-use-saved').checked,false);
  web.focus();web.checked=true;const count=ui.calls.length;await ui.event('assistant-web-search','change');assert.equal(ui.document.activeElement,web);assert.equal(ui.elements.get('assistant-question'),question);assert.equal(ui.hiddenTransitions(),transitions);assert.equal(ui.calls.length,count);assert.equal(ui.elements.get('assistant-send').textContent,'Research follow-up');assert.equal(ui.inspect().assistant.result.mode,'context');assert.equal(ui.inspect().assistant.followUp.mode,'context');
  question.value='Check this on the web';await ui.event('assistant-question','input');ui.elements.get('assistant-use-saved').checked=true;await ui.event('assistant-use-saved','change');assert.equal(ui.calls.length,count);await ui.event('assistant-form','submit');const payload=JSON.parse(ui.calls.at(-1).options.body);assert.equal(payload.mode,'research');assert.equal(payload.followUp.mode,'context');assert.equal(payload.useSaved,true);
});

test('turning web search off after Research stays off through Back, Quiet, hide and Resume follow-up',async()=>{
  const ui=await client();await ui.action('research');ui.elements.get('assistant-question').value='Original research';await ui.event('assistant-question','input');await ui.event('assistant-form','submit');await ui.action('follow-up');const web=ui.elements.get('assistant-web-search');assert.equal(web.checked,true);web.focus();web.checked=false;await ui.event('assistant-web-search','change');ui.elements.get('assistant-question').value='Explain without new search';await ui.event('assistant-question','input');ui.history.back();await flush();await ui.action('follow-up');assert.equal(web.checked,false);assert.equal(ui.elements.get('assistant-question').value,'Explain without new search');
  await ui.click('quiet');await ui.click('quiet');assert.equal(web.checked,false);ui.document.hidden=true;ui.documentEvents.get('visibilitychange')();await flush();ui.document.hidden=false;ui.documentEvents.get('visibilitychange')();await flush();assert.equal(web.checked,false);assert.equal(ui.inspect().assistant.mode,'context');assert.equal(ui.inspect().assistant.followUp.mode,'research');assert.equal(ui.elements.get('assistant-send').textContent,'Send follow-up');assert.equal(ui.calls.filter(call=>call.path.includes('/ask')).length,1);await ui.event('assistant-form','submit');const payload=JSON.parse(ui.calls.at(-1).options.body);assert.equal(payload.mode,'context');assert.equal(payload.followUp.mode,'research');
});

test('failed web follow-up keeps the prior answer and choice; a fresh Home Ask resets both',async()=>{
  let asks=0;const ui=await client(path=>path.includes('/ask')?++asks===1?done():new Response('data: {"type":"delta","text":"Partial search"}\n\ndata: {"type":"error","error":{"message":"Fictional failure"}}\n\n',{headers:{'Content-Type':'text/event-stream'}}):response(info));await complete(ui);const result=ui.inspect().assistant.result;await ui.action('follow-up');ui.elements.get('assistant-web-search').checked=true;await ui.event('assistant-web-search','change');ui.elements.get('assistant-question').value='Search draft';await ui.event('assistant-question','input');await ui.event('assistant-form','submit');assert.equal(ui.inspect().assistant.phase,'answer');assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.inspect().assistant.pendingResult.complete,false);assert.ok(ui.elements.get('assistant-save'));
  await ui.action('follow-up');assert.equal(ui.elements.get('assistant-web-search').checked,true);assert.equal(ui.elements.get('assistant-question').value,'Search draft');ui.history.back();await flush();await ui.action('home');await ui.action('ask');assert.equal(ui.elements.get('assistant-web-toggle').hidden,true);assert.equal(ui.elements.get('assistant-web-search').checked,false);assert.equal(ui.inspect().assistant.mode,'context');assert.equal(ui.inspect().assistant.followUp,null);assert.equal(ui.elements.get('assistant-question').value,'');
});

test('excerpt disclosure, both options and local input error preserve six native focus stops without auto-search',async()=>{
  const note={id,title:'Saved note',text:'Explicit context'};const ui=await client(path=>path.includes('/ask')?new Response(`data: ${JSON.stringify({type:'done',answer:'🌱'.repeat(2000)})}\n\n`,{headers:{'Content-Type':'text/event-stream'}}):response({...info,saved:[note]}));await complete(ui);await ui.action('follow-up');ui.elements.get('assistant-web-search').checked=true;await ui.event('assistant-web-search','change');ui.elements.get('assistant-question').value='Unsupported\u0080draft';await ui.event('assistant-question','input');const count=ui.calls.length;await ui.event('assistant-form','submit');assert.equal(ui.calls.length,count);assert.equal(ui.inspect().assistant.phase,'compose');assert.match(ui.elements.get('assistant-compose-notice').textContent,/unsupported/);assert.match(ui.elements.get('assistant-context-notice').textContent,/excerpts/);assert.equal(ui.elements.get('assistant-web-toggle').hidden,false);assert.equal(ui.elements.get('assistant-saved-toggle').hidden,false);assert.equal(ui.elements.get('assistant-web-search').checked,true);
  assert.deepEqual(ui.focusStops().sort(),['quiet','assistant-question','assistant-web-search','assistant-use-saved','assistant-send','assistant-compose-home'].sort());
});

function wakeLease(released=false){
  const listeners=new Set();return {released,releases:0,addEventListener(type,callback){assert.equal(type,'release');listeners.add(callback);},
    release(){this.releases++;this.released=true;for(const callback of listeners)callback();return Promise.resolve();},
    osRelease(){this.released=true;for(const callback of listeners)callback();},emitRelease(){for(const callback of listeners)callback();}};
}
function wakeBrowser({manual=false,failFirst=false,throwFirst=false,releasedFirst=false}={}){
  const requests=[],leases=[];const navigator={wakeLock:{request(type){
    assert.equal(type,'screen');const record={type};requests.push(record);
    if(requests.length===1&&throwFirst)throw new Error('Wake lock unavailable');
    if(requests.length===1&&failFirst)return Promise.reject(new Error('Wake lock denied'));
    if(manual)return new Promise((resolve,reject)=>{record.resolve=resolve;record.reject=reject;});
    const lease=wakeLease(requests.length===1&&releasedFirst);leases.push(lease);return Promise.resolve(lease);
  }}};return {navigator,requests,leases};
}
const gesture=async(ui,trusted=true)=>{ui.documentEvents.get('click')({isTrusted:trusted,detail:0});await flush();};

test('optional screen wake lock is acquired once when ready and held across ordinary assistant work without controls or requests',async()=>{
  const browser=wakeBrowser();const ui=await client(undefined,token,browser);assert.equal(browser.requests.length,1);const lease=browser.leases[0];assert.equal(lease.releases,0);assert.equal(ui.document.activeElement.id,'assistant-ask');assert.equal(ui.focusStops().length,5);assert.deepEqual(ui.calls.map(call=>call.path),['/api/device/assistant']);
  await complete(ui);await ui.action('follow-up');ui.elements.get('assistant-question').value='Draft';await ui.event('assistant-question','input');ui.history.back();await flush();await ui.action('home');await ui.action('return-answer');assert.equal(browser.requests.length,1);assert.equal(lease.releases,0);assert.equal(ui.inspect().assistant.result.complete,true);assert.equal(ui.calls.filter(call=>call.path.includes('/ask')).length,1);
});

test('wake lock waits for scoped readiness, supports Saved when AI is unconfigured, and excludes legacy or failed setup',async()=>{
  let ready;const browser=wakeBrowser();const ui=await client(()=>new Promise(resolve=>{ready=resolve;}),token,browser);assert.equal(ui.inspect().assistant.phase,'loading');assert.equal(browser.requests.length,0);ready(response({...info,configured:false}));await flush();assert.equal(ui.inspect().assistant.phase,'home');assert.equal(browser.requests.length,1);assert.equal(ui.elements.get('assistant-ask'),undefined);
  for(const [status,code] of [[403,'assistant_pair_required'],[503,'temporary_error']]){const unavailable=wakeBrowser();const blocked=await client(()=>response({error:{code}},status),token,unavailable);assert.ok(['legacy','setup-error'].includes(blocked.inspect().assistant.phase));await gesture(blocked);assert.equal(unavailable.requests.length,0);}
});

test('Quiet, Companion and nonready access release the lease; eligible return reacquires once',async()=>{
  let fail=false;const browser=wakeBrowser();const ui=await client(path=>fail?response({error:{code:'temporary_error'}},503):response(info),token,browser);const first=browser.leases[0],calls=ui.calls.length;
  await ui.click('quiet');assert.equal(first.releases,1);await gesture(ui);assert.equal(browser.requests.length,1);await ui.click('quiet');assert.equal(browser.requests.length,2);assert.equal(ui.calls.length,calls);
  const second=browser.leases[1];await ui.action('companion');assert.equal(second.releases,1);assert.equal(browser.requests.length,2);await ui.click('companion-home');assert.equal(browser.requests.length,3);const third=browser.leases[2];fail=true;await ui.action('saved');assert.equal(third.releases,1);assert.equal(ui.inspect().assistant.phase,'setup-error');await gesture(ui);assert.equal(browser.requests.length,3);
});

test('OS release never retries on render or synthetic input; a native click retries without moving focus or losing draft',async()=>{
  const browser=wakeBrowser();const ui=await client(undefined,token,browser);const first=browser.leases[0];first.osRelease();await complete(ui);await ui.action('follow-up');const question=ui.elements.get('assistant-question');question.value='Committed draft';await ui.event('assistant-question','input');assert.equal(browser.requests.length,1);await gesture(ui,false);assert.equal(browser.requests.length,1);const calls=ui.calls.length;
  await gesture(ui);assert.equal(browser.requests.length,2);assert.equal(ui.document.activeElement,question);assert.equal(question.value,'Committed draft');assert.equal(ui.calls.length,calls);first.emitRelease();await gesture(ui);assert.equal(browser.requests.length,2);assert.equal(browser.leases[1].releases,0);
});

test('wake lock denial and synchronous API failure remain optional and retry only on the next trusted gesture',async()=>{
  for(const options of [{failFirst:true},{throwFirst:true}]){const browser=wakeBrowser(options);const ui=await client(undefined,token,browser);assert.equal(browser.requests.length,1);await ui.action('ask');const question=ui.elements.get('assistant-question');for(const text of ['First draft','Second draft']){question.value=text;await ui.event('assistant-question','input');}assert.equal(browser.requests.length,1);await gesture(ui,false);assert.equal(browser.requests.length,1);await gesture(ui);assert.equal(browser.requests.length,2);assert.equal(ui.document.activeElement,question);assert.equal(question.value,'Second draft');assert.equal(ui.calls.length,1);}
});

test('pending acquisitions deduplicate and a grant delivered after leaving is released immediately',async()=>{
  for(const leave of ['quiet','pagehide','disconnect']){const browser=wakeBrowser({manual:true});const ui=await client(undefined,token,browser);await gesture(ui);await gesture(ui);assert.equal(browser.requests.length,1);
    if(leave==='quiet')await ui.click('quiet');else if(leave==='pagehide'){ui.windowEvents.get('pagehide')();await flush();}else{ui.disconnect();await flush();}
    const late=wakeLease();browser.requests[0].resolve(late);await flush();assert.equal(late.releases,1);assert.equal(browser.requests.length,1);await gesture(ui);assert.equal(browser.requests.length,1);
  }
});

test('hide then visible while acquisition is pending releases an old grant and acquires once for the latest eligible state',async()=>{
  for(const outcome of ['grant','denial']){const browser=wakeBrowser({manual:true});const ui=await client(undefined,token,browser);ui.document.hidden=true;ui.documentEvents.get('visibilitychange')();await flush();ui.document.hidden=false;ui.documentEvents.get('visibilitychange')();await flush();assert.equal(browser.requests.length,1);assert.equal(ui.inspect().assistant.phase,'home');const late=wakeLease();
    if(outcome==='grant')browser.requests[0].resolve(late);else browser.requests[0].reject(new Error('Old request denied'));await flush();assert.equal(browser.requests.length,2);assert.equal(late.releases,outcome==='grant'?1:0);const latest=wakeLease();browser.requests[1].resolve(latest);await flush();late.emitRelease();await gesture(ui);assert.equal(browser.requests.length,2);assert.equal(latest.releases,0);
  }
});

test('pagehide releases wake lock and BFCache return waits for revalidation while retaining the follow-up draft',async()=>{
  const browser=wakeBrowser();let reads=0,ready;const ui=await client(path=>path.includes('/ask')?done():++reads===1?response(info):new Promise(resolve=>{ready=resolve;}),token,browser);await complete(ui);await ui.action('follow-up');ui.elements.get('assistant-web-search').checked=true;await ui.event('assistant-web-search','change');ui.elements.get('assistant-question').value='Return draft';await ui.event('assistant-question','input');const result=ui.inspect().assistant.result;ui.windowEvents.get('pagehide')();await flush();assert.equal(browser.leases[0].releases,1);assert.equal(ui.inspect().assistant.question,'Return draft');
  ui.windowEvents.get('pageshow')({persisted:true});await flush();assert.equal(ui.inspect().assistant.phase,'loading');assert.equal(browser.requests.length,1);ready(response(info));await flush();assert.equal(browser.requests.length,2);assert.equal(ui.inspect().assistant.phase,'compose');assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.elements.get('assistant-question').value,'Return draft');assert.equal(ui.elements.get('assistant-web-search').checked,true);assert.equal(ui.calls.filter(call=>call.path.includes('/ask')).length,1);
});

test('already released grants do not loop; explicit disconnect or revocation releases a current lease',async()=>{
  const browser=wakeBrowser({releasedFirst:true});const ui=await client(undefined,token,browser);assert.equal(browser.requests.length,1);await ui.action('ask');ui.elements.get('assistant-question').value='Question';await ui.event('assistant-question','input');assert.equal(browser.requests.length,1);await gesture(ui);assert.equal(browser.requests.length,2);ui.disconnect();await flush();assert.equal(browser.leases[1].releases,1);await gesture(ui);assert.equal(browser.requests.length,2);
  const revoked=wakeBrowser();const invalid=await client(path=>path.includes('/ask')?response({error:{code:'device_revoked'}},401):response(info),token,revoked);await complete(invalid);assert.equal(invalid.inspect().token,null);assert.equal(revoked.leases[0].releases,1);await gesture(invalid);assert.equal(revoked.requests.length,1);
});

const online=async(ui,trusted=true)=>{ui.windowEvents.get('online')({isTrusted:trusted});await flush();};
async function metadataDeadline(ui){
  const entry=[...ui.timers.entries()].find(([,timer])=>timer.delay===12000);assert.ok(entry,'A metadata check has its 12-second deadline');ui.timers.delete(entry[0]);entry[1].fn();await flush();
}

test('stalled connection check offers Try again without losing the native follow-up draft, choice or completed answer',async()=>{
  let reads=0,late;const note={id,title:'Saved note',text:'Explicit context'};const metadata={...info,saved:[note]};
  const ui=await client(path=>path.includes('/ask')?new Response(`data: ${JSON.stringify({type:'done',answer:'Long answer '.repeat(40)})}\n\n`,{headers:{'Content-Type':'text/event-stream'}}):++reads===2?new Promise(resolve=>{late=resolve;}):response(metadata));
  await complete(ui);await ui.action('next');const result=ui.inspect().assistant.result,page=ui.inspect().assistant.page;await ui.action('follow-up');const question=ui.elements.get('assistant-question');question.value='Committed follow-up';await ui.event('assistant-question','input');ui.elements.get('assistant-web-search').checked=true;await ui.event('assistant-web-search','change');ui.elements.get('assistant-use-saved').checked=true;await ui.event('assistant-use-saved','change');
  ui.document.hidden=true;ui.documentEvents.get('visibilitychange')();await flush();ui.document.hidden=false;ui.documentEvents.get('visibilitychange')();await flush();assert.equal(ui.inspect().assistant.phase,'loading');const check=ui.calls.at(-1);await metadataDeadline(ui);
  assert.equal(check.options.signal.aborted,true);assert.equal(ui.timers.size,0);assert.equal(ui.inspect().assistant.phase,'setup-error');assert.match(ui.inspect().assistant.notice,/took too long.*place is kept/);assert.equal(ui.elements.get('assistant-main').dataset.assistantAction,'retry');assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.inspect().assistant.page,page);assert.equal(ui.inspect().assistant.question,'Committed follow-up');assert.equal(ui.inspect().token,token);assert.equal(ui.saved.get('aster-device-v1'),token);
  await online(ui,false);assert.equal(reads,2);await ui.action('retry');assert.equal(reads,3);assert.equal(ui.inspect().assistant.phase,'compose');assert.equal(ui.elements.get('assistant-question'),question);assert.equal(ui.document.activeElement,question);assert.equal(question.value,'Committed follow-up');assert.equal(ui.elements.get('assistant-web-search').checked,true);assert.equal(ui.elements.get('assistant-use-saved').checked,true);assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.inspect().assistant.page,page);assert.equal(ui.calls.filter(call=>call.path.includes('/ask')).length,1);assert.equal(ui.timers.size,0);
  late(response({error:{code:'device_revoked'}},401));await flush();assert.equal(ui.inspect().token,token);assert.equal(ui.inspect().assistant.phase,'compose');assert.equal(ui.inspect().assistant.result,result);
});

test('trusted network return coalesces one free scope check and restores the current draft without replaying work',async()=>{
  let reads=0,ready;const ui=await client(path=>path.includes('/ask')?done():++reads===2?Promise.reject(new Error('Offline')):reads===3?new Promise(resolve=>{ready=resolve;}):response(info));
  await complete(ui);const result=ui.inspect().assistant.result;await ui.action('follow-up');const question=ui.elements.get('assistant-question');question.value='Why on the web?';await ui.event('assistant-question','input');ui.elements.get('assistant-web-search').checked=true;await ui.event('assistant-web-search','change');const reference=ui.inspect().assistant.followUp;
  ui.document.hidden=true;ui.documentEvents.get('visibilitychange')();await flush();ui.document.hidden=false;ui.documentEvents.get('visibilitychange')();await flush();assert.equal(ui.inspect().assistant.phase,'setup-error');assert.equal(reads,2);await online(ui,false);assert.equal(reads,2);
  for(let i=0;i<5;i++)ui.windowEvents.get('online')({isTrusted:true});await flush();assert.equal(reads,3);assert.equal(ui.inspect().assistant.phase,'loading');assert.equal(ui.timers.size,1);await online(ui);assert.equal(reads,3);ready(response(info));await flush();
  assert.equal(ui.inspect().assistant.phase,'compose');assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.inspect().assistant.followUp,reference);assert.equal(question.value,'Why on the web?');assert.equal(ui.document.activeElement,question);assert.equal(ui.elements.get('assistant-web-search').checked,true);assert.equal(ui.calls.filter(call=>call.path.includes('/ask')).length,1);assert.equal(ui.calls.filter(call=>call.options.method==='POST').length,1);assert.equal(ui.timers.size,0);await online(ui);assert.equal(reads,3);
});

test('online hints never interrupt ready Home, composer, completed answer, paid stream or Saved mutation',async()=>{
  let delayAsk=false,finishAsk,finishSave;const note={id,title:'Original question',text:'Saved'};const ui=await client(path=>path.endsWith('/save')?new Promise(resolve=>{finishSave=resolve;}):path.includes('/ask')?delayAsk?new Promise(resolve=>{finishAsk=resolve;}):done():response(info));
  await online(ui);assert.equal(ui.calls.length,1);await ui.action('ask');await online(ui);assert.equal(ui.calls.length,1);ui.elements.get('assistant-question').value='Ready draft';await ui.event('assistant-question','input');delayAsk=true;await ui.event('assistant-form','submit');const request=ui.calls.at(-1);await online(ui);assert.equal(ui.inspect().assistant.phase,'working');assert.equal(request.options.signal.aborted,false);assert.equal(ui.calls.length,2);
  finishAsk(done());await flush();const result=ui.inspect().assistant.result;await online(ui);assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.calls.length,2);await ui.action('save');const write=ui.calls.at(-1);await online(ui);assert.equal(ui.inspect().assistant.busy,true);assert.equal(write.options.signal.aborted,false);assert.equal(ui.calls.length,3);finishSave(response({...info,saved:[note],id,version:1}));await flush();assert.equal(result.saved,true);assert.equal(ui.calls.filter(call=>call.path==='/api/device/assistant').length,1);assert.deepEqual([...ui.timers.values()].map(timer=>timer.delay),[900],'Only the existing answer-ready attention remains');
});

test('network-return recovery stays off in Quiet, while hidden or stopped, and after disconnect',async()=>{
  for(const leave of ['quiet','hidden','pagehide','disconnect']){
    const ui=await client(()=>response({error:{code:'temporary_error'}},503));assert.equal(ui.inspect().assistant.phase,'setup-error');
    if(leave==='quiet')await ui.click('quiet');else if(leave==='hidden'){ui.document.hidden=true;ui.documentEvents.get('visibilitychange')();await flush();}else if(leave==='pagehide'){ui.windowEvents.get('pagehide')();await flush();}else{ui.disconnect();await flush();}
    const calls=ui.calls.length;await online(ui);assert.equal(ui.calls.length,calls);assert.equal(ui.calls.filter(call=>call.path==='/api/device/assistant').length,1);
  }
});

test('online cannot repair a legacy scope or start metadata while the optional Companion view is active',async()=>{
  const legacy=await client(()=>response({error:{code:'assistant_pair_required'}},403));await online(legacy);assert.equal(legacy.calls.length,1);assert.equal(legacy.inspect().assistant.phase,'legacy');
  const ui=await client(path=>path.includes('/state')?response({status:'offline',version:1,display:{kind:'idle',copy:'Waiting',page:0,total:1}}):response({error:{code:'temporary_error'}},503));await ui.action('companion');const calls=ui.calls.length;await online(ui);assert.equal(ui.inspect().assistantMode,false);assert.equal(ui.calls.length,calls);assert.equal(ui.calls.filter(call=>call.path==='/api/device/assistant').length,1);
});

test('a network recovery interrupted by hide settles without late auth effects and permits a fresh foreground check',async()=>{
  let reads=0,old,latest;const ui=await client(()=>++reads===1?Promise.reject(new Error('Offline')):reads===2?new Promise(resolve=>{old=resolve;}):new Promise(resolve=>{latest=resolve;}));await online(ui);assert.equal(reads,2);const cancelled=ui.calls.at(-1);
  ui.document.hidden=true;ui.documentEvents.get('visibilitychange')();await flush();assert.equal(cancelled.options.signal.aborted,true);assert.equal(ui.timers.size,0);await online(ui);assert.equal(reads,2);ui.document.hidden=false;ui.documentEvents.get('visibilitychange')();await flush();assert.equal(reads,3);assert.equal(ui.inspect().assistant.phase,'loading');await online(ui);assert.equal(reads,3);
  latest(response(info));await flush();assert.equal(ui.inspect().assistant.phase,'home');assert.equal(ui.timers.size,0);old(response({error:{code:'device_revoked'}},401));await flush();assert.equal(ui.inspect().token,token);assert.equal(ui.inspect().assistant.phase,'home');assert.equal(ui.calls.filter(call=>call.options.method==='POST').length,0);
});

test('failed online scope checks have no retry timer or automatic paid replay',async()=>{
  const ui=await client(()=>response({error:{code:'rate_limited'}},429));assert.equal(ui.inspect().assistant.phase,'setup-error');for(let i=0;i<4;i++)ui.windowEvents.get('online')({isTrusted:true});await flush();assert.equal(ui.calls.length,2);assert.equal(ui.inspect().assistant.phase,'setup-error');assert.equal(ui.timers.size,0);await flush();assert.equal(ui.calls.length,2);assert.equal(ui.calls.filter(call=>call.options.method==='POST').length,0);
});

async function exitQuiet(ui,method){
  if(method==='resume')await ui.click('quiet');else{ui.history.back();await flush();}
}

test('Resume and system Back recover a connection missed during Quiet with one free check and the exact saved follow-up place',async()=>{
  for(const method of ['resume','back']){
    let reads=0,ready,saved=[];const browser=wakeBrowser();const metadata=()=>({...info,saved,version:saved.length});
    const ui=await client((path,request)=>{
      if(path.endsWith('/save')){const body=JSON.parse(request.body);saved=[{id:body.requestId,title:body.title,text:body.text}];return response({...metadata(),id});}
      if(path.includes('/ask'))return new Response(`data: ${JSON.stringify({type:'done',answer:'Original answer '.repeat(35)})}\n\n`,{headers:{'Content-Type':'text/event-stream'}});
      return ++reads===2?Promise.reject(new Error('Offline')):reads===3?new Promise(resolve=>{ready=resolve;}):response(metadata());
    },token,browser);
    await complete(ui);await ui.action('next');await ui.action('save');const result=ui.inspect().assistant.result,page=ui.inspect().assistant.page,undo=ui.inspect().assistant.undo;
    await ui.action('follow-up');const question=ui.elements.get('assistant-question');question.value='Keep my web follow-up';await ui.event('assistant-question','input');ui.elements.get('assistant-web-search').checked=true;await ui.event('assistant-web-search','change');ui.elements.get('assistant-use-saved').checked=true;await ui.event('assistant-use-saved','change');const reference=ui.inspect().assistant.followUp;
    ui.document.hidden=true;ui.documentEvents.get('visibilitychange')();await flush();ui.document.hidden=false;ui.documentEvents.get('visibilitychange')();await flush();assert.equal(ui.inspect().assistant.phase,'setup-error');await ui.click('quiet');assert.equal(ui.elements.get('quiet').textContent,'Resume');await online(ui);assert.equal(reads,2);
    await exitQuiet(ui,method);assert.equal(ui.saved.get('aster-quiet-v1'),'false');assert.equal(ui.inspect().assistant.phase,'loading');assert.equal(reads,3);assert.equal(browser.requests.length,1,'Wake readiness awaits valid scope');assert.equal(ui.timers.size,1);await online(ui);assert.equal(reads,3);ready(response(metadata()));await flush();
    assert.equal(browser.requests.length,2);assert.equal(ui.inspect().assistant.phase,'compose');assert.equal(ui.elements.get('assistant-question'),question);assert.equal(ui.document.activeElement,question);assert.equal(question.value,'Keep my web follow-up');assert.equal(ui.elements.get('assistant-web-search').checked,true);assert.equal(ui.elements.get('assistant-use-saved').checked,true);assert.equal(ui.inspect().assistant.followUp,reference);assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.inspect().assistant.page,page);assert.equal(result.saveId,id);assert.equal(result.saved,true);assert.equal(ui.inspect().assistant.undo,undo);assert.equal(ui.calls.filter(call=>call.path.includes('/ask')).length,1);assert.equal(ui.calls.filter(call=>call.path.endsWith('/save')).length,1);assert.equal(ui.timers.size,0);
  }
});

test('a failed Quiet recovery stays paused with its draft and uses normal manual Try again without paid replay',async()=>{
  let reads=0;const ui=await client(path=>path.includes('/ask')?done():[2,3].includes(++reads)?Promise.reject(new Error('Still offline')):response(info));
  await complete(ui);const result=ui.inspect().assistant.result;await ui.action('follow-up');const question=ui.elements.get('assistant-question');question.value='Preserved draft';await ui.event('assistant-question','input');ui.document.hidden=true;ui.documentEvents.get('visibilitychange')();await flush();ui.document.hidden=false;ui.documentEvents.get('visibilitychange')();await flush();assert.equal(reads,2);
  await ui.click('quiet');await ui.click('quiet');assert.equal(reads,3);assert.equal(ui.inspect().assistant.phase,'setup-error');assert.match(ui.inspect().assistant.notice,/Still offline/);assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.inspect().assistant.question,'Preserved draft');assert.equal(ui.elements.get('assistant-main').dataset.assistantAction,'retry');assert.equal(ui.timers.size,0);await flush();assert.equal(reads,3);
  await ui.action('retry');assert.equal(reads,4);assert.equal(ui.inspect().assistant.phase,'compose');assert.equal(ui.document.activeElement,question);assert.equal(question.value,'Preserved draft');assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.calls.filter(call=>call.path.includes('/ask')).length,1);
});

test('leaving Quiet is entirely local for ready Home, composer, answer, a paid stream and a pending note write',async()=>{
  for(const method of ['resume','back']){
    let finishAsk,finishSave;const ui=await client(path=>path.endsWith('/save')?new Promise(resolve=>{finishSave=resolve;}):path.includes('/ask')?new Promise(resolve=>{finishAsk=resolve;}):response(info));
    await ui.click('quiet');await exitQuiet(ui,method);assert.equal(ui.inspect().assistant.phase,'home');assert.equal(ui.calls.length,1);await ui.action('ask');const question=ui.elements.get('assistant-question');question.value='Ready draft';await ui.event('assistant-question','input');await ui.click('quiet');await exitQuiet(ui,method);assert.equal(ui.inspect().assistant.phase,'compose');assert.equal(ui.document.activeElement,question);assert.equal(question.value,'Ready draft');assert.equal(ui.calls.length,1);
    await ui.event('assistant-form','submit');const ask=ui.calls.at(-1);await ui.click('quiet');await exitQuiet(ui,method);assert.equal(ui.inspect().assistant.phase,'working');assert.equal(ask.options.signal.aborted,false);assert.equal(ui.calls.length,2);finishAsk(done());await flush();const result=ui.inspect().assistant.result;
    await ui.click('quiet');await exitQuiet(ui,method);assert.equal(ui.inspect().assistant.phase,'answer');assert.equal(ui.inspect().assistant.result,result);assert.equal(ui.calls.length,2);await ui.action('save');const write=ui.calls.at(-1);await ui.click('quiet');await exitQuiet(ui,method);assert.equal(ui.inspect().assistant.busy,true);assert.equal(write.options.signal.aborted,false);assert.equal(ui.calls.length,3);finishSave(response({...info,saved:[{id,title:'Ready draft',text:'Saved'}],id,version:1}));await flush();assert.equal(result.saved,true);assert.equal(ui.calls.filter(call=>call.path==='/api/device/assistant').length,1);
  }
});

test('Quiet exit does not revalidate hidden, stopped, legacy or optional Companion states',async()=>{
  for(const method of ['resume','back'])for(const guard of ['hidden','stopped','legacy','companion']){
    const ui=await client(path=>path.includes('/state')?response({status:'offline',version:1,display:{kind:'idle',copy:'Waiting',page:0,total:1}}):response({error:{code:guard==='legacy'?'assistant_pair_required':'temporary_error'}},guard==='legacy'?403:503));
    if(guard==='companion')await ui.action('companion');await ui.click('quiet');if(guard==='hidden'){ui.document.hidden=true;ui.documentEvents.get('visibilitychange')();await flush();}else if(guard==='stopped'){ui.windowEvents.get('pagehide')();await flush();}
    const calls=ui.calls.length;await exitQuiet(ui,method);assert.equal(ui.calls.length,calls);assert.equal(ui.calls.filter(call=>call.path==='/api/device/assistant').length,1);assert.equal(ui.saved.get('aster-quiet-v1'),'false');if(guard==='legacy')assert.equal(ui.inspect().assistant.phase,'legacy');if(guard==='companion')assert.equal(ui.inspect().assistantMode,false);
  }
});

test('a stalled Quiet recovery remains bounded to 12 seconds and cannot acquire wake readiness or retry itself',async()=>{
  let reads=0,late;const browser=wakeBrowser();const ui=await client(()=>++reads===1?Promise.reject(new Error('Offline')):new Promise(resolve=>{late=resolve;}),token,browser);await ui.click('quiet');await ui.click('quiet');assert.equal(reads,2);assert.equal(ui.inspect().assistant.phase,'loading');const request=ui.calls.at(-1);await ui.click('quiet');await ui.click('quiet');await online(ui);assert.equal(reads,2);await metadataDeadline(ui);assert.equal(ui.inspect().assistant.phase,'setup-error');assert.match(ui.inspect().assistant.notice,/took too long/);assert.equal(request.options.signal.aborted,true);assert.equal(browser.requests.length,0);assert.equal(ui.timers.size,0);await flush();assert.equal(reads,2);
  late(response(info));await flush();assert.equal(ui.inspect().assistant.phase,'setup-error');assert.equal(browser.requests.length,0);assert.equal(ui.calls.filter(call=>call.options.method==='POST').length,0);
});
