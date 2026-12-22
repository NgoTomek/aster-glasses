import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
import {webcrypto} from 'node:crypto';
import {CompanionAccess,hostedStreamEndpoint} from '../companion-auth.js';
import {LiveCapture} from '../live-capture.js';

const modules=await Promise.all(['core','research-core','live-context','memory-core','meeting-brief-core',
  'meeting-brief-ui','brief-research-core','brief-research-ui','glance-ui','next-steps-core','tools','icons']
  .map(name=>import(`../${name}.js`)));
const globals=Object.assign({},...modules),token='a'.repeat(48),newToken='b'.repeat(48),owner='c'.repeat(64);
const appSource=readFileSync(new URL('../app.js',import.meta.url),'utf8').replace(/^import .*$/gm,'').replace(/^init\(\)\.catch\(failure\);$/m,'');
const reply=(status,data)=>({status,ok:status>=200&&status<300,json:async()=>data});
function deferred(){let resolve;const promise=new Promise(yes=>resolve=yes);return {resolve,promise};}
function store(initial={}){const map=new Map(Object.entries(initial));return {map,getItem:key=>map.get(key)||null,setItem:(key,value)=>map.set(key,value),removeItem:key=>map.delete(key)};}
function fixture(fetchImpl,{cachedToken=null,stateWrite,streamMeta}={}){
  const streams=[];
  const requests=[],handlers=new Map(),local=store({'aster.pairing-owner.v1':owner}),session=store(cachedToken?{'aster.companion-session.v1':cachedToken}:{}),elements=new Map();
  const element=()=>({innerHTML:'',textContent:'',className:'',style:{},dataset:{},open:false,disabled:false,value:'',classList:{add(){},remove(){}},querySelector(){return null;},querySelectorAll(){return [];},addEventListener(){},close(){this.open=false;},showModal(){this.open=true;},focus(){document.activeElement=this;},closest(){return null;},contains(){return false;}});
  const document={body:{},activeElement:null,querySelector(selector){if(selector==='meta[name="aster-stream-endpoint"]')return streamMeta===undefined?null:{getAttribute:()=>streamMeta};if(!elements.has(selector))elements.set(selector,element());return elements.get(selector);},getElementById:()=>null,querySelectorAll:()=>[],addEventListener:(name,handler)=>handlers.set(name,handler)};
  const fetch=async(path,options={})=>{requests.push({path,options});return fetchImpl(path,options);};
  class Access extends CompanionAccess{constructor(options){super({...options,localStorage:local,sessionStorage:session,cryptoImpl:webcrypto,fetchImpl:fetch});}}
  class Recorder{static isTypeSupported(){return true;}constructor(stream,options){this.mimeType=options.mimeType;this.state='inactive';}start(){this.state='recording';}stop(){this.state='inactive';queueMicrotask(()=>{this.ondataavailable?.({data:new Blob(['retained-audio'],{type:this.mimeType})});this.onstop?.();});}}
  class Capture extends LiveCapture{constructor(options){super({...options,MediaRecorderClass:Recorder,AudioContextClass:null,mediaDevices:{getUserMedia:async()=>{const track={readyState:'live',stop(){this.readyState='ended';},addEventListener(){},removeEventListener(){}};const stream={track,getAudioTracks:()=>[track],getTracks:()=>[track]};streams.push(stream);return stream;}},setTimeoutFn:()=>1,clearTimeoutFn(){},now:()=>0});}}
  const context=vm.createContext({...globals,e:globals.escapeHTML,document,window:{addEventListener(){}},localStorage:local,CompanionAccess:Access,hostedStreamEndpoint,fetch,
    structuredClone,crypto:webcrypto,performance,AbortController,DOMException,Blob,URL,LiveCapture:Capture,storage:{async put(){},async setLiveState(id,status){if(stateWrite)await stateWrite(id,status);return {...vm.runInContext('current',context),liveStatus:status};}},setTimeout:()=>1,clearTimeout(){},setInterval:()=>1,
    FormData:class{constructor(form){this.form=form;}get(name){return this.form.values?.[name]||null;}},
    streamAnswer:async(task,options)=>{await options.fetchImpl('/api/ask/stream',{method:'POST',headers:{'X-Aster-Token':options.token},body:JSON.stringify(task)});throw new Error('Test request completed.');}});
  vm.runInContext(appSource,context,{filename:'app.js'});
  const run=code=>vm.runInContext(code,context);run('storageReady=true;');
  return {run,requests,session,local,elements,handlers,streams};
}

test('public hosted status enables local examples while locking AI and pairing calls',async()=>{
  const f=fixture(()=>reply(200,{authorizationRequired:true,authorized:false,configured:true,model:'test-model'}));
  await f.run('refreshStatus()');assert.equal(f.run('status.configured'),false);assert.equal(f.run('status.providerConfigured'),true);assert.equal(f.run('status.token'),null);
  f.run('showPairing()');assert.match(f.elements.get('#dialog').innerHTML,/access-form/);assert.doesNotMatch(f.elements.get('#dialog').innerHTML,/pairing-form/);
  await assert.rejects(f.run('api("/api/ask",{question:"private"})'),/Unlock/);assert.deepEqual(f.requests.map(request=>request.path),['/api/status','/api/status']);
  assert.ok(f.elements.get('#app').innerHTML.includes('Example meeting'));
});
test('valid cached session is confirmed with the same owner and remains out of HTML',async()=>{
  const f=fixture(()=>reply(200,{authorizationRequired:true,authorized:true,configured:true,model:'test-model'}),{cachedToken:token});
  await f.run('refreshStatus()');assert.equal(f.run('status.token'),token);assert.equal(f.run('status.configured'),true);
  assert.equal(f.requests[0].options.headers['X-Aster-Token'],token);assert.equal(f.requests[0].options.headers['X-Aster-Owner'],owner);
  f.run('showSettings()');assert.ok(!f.elements.get('#dialog').innerHTML.includes(token));assert.ok(!f.elements.get('#app').innerHTML.includes(token));
});
test('public status cannot bootstrap a hosted token even if it contains a token field',async()=>{
  const f=fixture(()=>reply(200,{authorizationRequired:true,authorized:false,configured:true,token:'server-wide-token'}));
  await f.run('refreshStatus()');assert.equal(f.run('status.token'),null);assert.equal(f.session.map.size,0);
});
test('rejected cached status removes access without changing saved memory or pairing owner',async()=>{
  const f=fixture(()=>reply(200,{authorizationRequired:true,authorized:false,configured:true}),{cachedToken:token});
  f.run('memories=[{id:"kept",text:"Retained note"}];pairingClient={publishSoon(){},stop(){globalThis.stopped=true;}}');
  await f.run('refreshStatus()');assert.equal(f.session.getItem('aster.companion-session.v1'),null);assert.equal(f.local.getItem('aster.pairing-owner.v1'),owner);assert.equal(f.run('memories[0].text'),'Retained note');assert.equal(f.run('stopped'),true);
});
test('an old public status response cannot clear a newer confirmed unlock',async()=>{
  const slow=deferred();let statuses=0;
  const f=fixture(path=>path==='/api/auth/session'?reply(200,{token:newToken,expiresIn:604800}):++statuses===1?slow.promise:reply(200,{authorizationRequired:true,authorized:true,configured:true}));
  f.run('status={authorizationRequired:true,authorized:false,configured:false,token:null}');
  const old=f.run('refreshStatus()');await f.run('unlockCompanion("private-code")');slow.resolve(reply(200,{authorizationRequired:true,authorized:false,configured:true}));await old;
  assert.equal(f.run('status.token'),newToken);assert.equal(f.run('status.authorized'),true);assert.equal(f.session.getItem('aster.companion-session.v1'),newToken);
});
test('a 401 stops the bridge and locks the companion without retrying the paid request',async()=>{
  const f=fixture(path=>path==='/api/status'?reply(200,{authorizationRequired:true,authorized:true,configured:true}):reply(401,{error:{message:'Enter your access code again.'}}),{cachedToken:token});
  await f.run('refreshStatus()');f.run('memories=[{id:"kept",text:"Retained note"}];pairingClient={publishSoon(){},stop(){globalThis.stopped=true;}}');
  await assert.rejects(f.run('api("/api/ask",{question:"private"})'),/access code/);
  assert.equal(f.requests.filter(request=>request.path==='/api/ask').length,1);assert.equal(f.run('stopped'),true);assert.equal(f.run('status.authorized'),false);assert.equal(f.run('memories[0].text'),'Retained note');
});
test('research requests use the authorization wrapper for both session and owner',async()=>{
  const f=fixture(path=>path==='/api/status'?reply(200,{authorizationRequired:true,authorized:true,configured:true,model:'test-model'}):reply(401,{error:{message:'expired'}}),{cachedToken:token});
  await f.run('refreshStatus()');f.run('research.query="What is a useful prototype?"');await f.run('launchResearch()');
  const request=f.requests.find(value=>value.path==='/api/ask/stream');assert.ok(request);assert.equal(request.options.headers['X-Aster-Token'],token);assert.equal(request.options.headers['X-Aster-Owner'],owner);assert.equal(f.run('status.authorized'),false);
});
test('access submit clears the password input immediately before awaiting authorization',async()=>{
  const slow=deferred(),f=fixture(()=>slow.promise);
  f.run('status={authorizationRequired:true,authorized:false,configured:false};unlockCompanion=async code=>{globalThis.submittedCode=code;await fetch("/api/auth/session");}');
  const input={value:'private-code'},form={id:'access-form',dataset:{},values:{code:'private-code'},querySelector:()=>input};let prevented=false;
  f.handlers.get('submit')({target:form,preventDefault(){prevented=true;}});
  assert.equal(prevented,true);assert.equal(input.value,'');assert.equal(f.run('submittedCode'),'private-code');assert.equal(f.session.map.size,0);assert.equal(f.local.map.size,1);
  slow.resolve(reply(200,{}));await Promise.resolve();
});
test('loopback configuration retains the existing local token flow',async()=>{
  const f=fixture(()=>reply(200,{configured:true,model:'test-model',token:'local-server-token'}));
  await f.run('refreshStatus()');assert.equal(f.run('status.token'),'local-server-token');f.run('showSettings()');assert.match(f.elements.get('#dialog').innerHTML,/configure_ai\.py/);assert.doesNotMatch(f.elements.get('#dialog').innerHTML,/access-form/);
});

for(const action of ['lock','expiry'])test(`${action} pauses live capture immediately and retains queued audio without an unauthorized upload`,async()=>{
  const f=fixture(path=>path==='/api/status'?reply(200,{authorizationRequired:true,authorized:true,configured:true}):reply(401,{error:{message:'expired'}}),{cachedToken:token});
  await f.run('refreshStatus()');await f.run('startLiveContext()');assert.equal(f.streams[0].track.readyState,'live');
  if(action==='lock')await f.run('lockCompanion()');else await assert.rejects(f.run('api("/api/ask",{question:"one"})'),/expired/);
  assert.equal(f.streams[0].track.readyState,'ended');
  for(let index=0;index<24;index++)await Promise.resolve();
  assert.equal(f.run('liveController.state'),'paused');assert.equal(f.run('liveController.snapshot().pending'),1);assert.equal(f.run('liveController.snapshot().failedSegment.blob.size'),14);
  assert.equal(f.requests.filter(request=>request.path==='/api/transcribe/segment').length,0);assert.equal(f.run('status.authorized'),false);
  f.run('if(liveDownload)URL.revokeObjectURL(liveDownload.url);liveController.dispose();');
});

test('lock cancels a live start awaiting storage and commits stopped state without acquiring a microphone',async()=>{
  const held=deferred(),writes=[];
  const f=fixture(()=>reply(200,{authorizationRequired:true,authorized:true,configured:true}),{cachedToken:token,stateWrite:async(id,value)=>{writes.push(value.state);if(value.state==='active')await held.promise;}});
  await f.run('refreshStatus()');f.run('current={...structuredClone(EXAMPLE),id:"real-meeting",kind:"meeting"};sessions=[current]');
  const starting=f.run('startLiveContext()');for(let index=0;index<8;index++)await Promise.resolve();assert.deepEqual(writes,['active']);assert.equal(f.run('liveStarting'),true);
  await f.run('lockCompanion()');held.resolve();await starting;await f.run('liveStatusQueue');
  assert.equal(f.streams.length,0);assert.equal(f.run('liveStarting'),false);assert.equal(f.run('liveController'),null);assert.deepEqual(writes,['active','stopped']);assert.equal(f.run('current.liveStatus.state'),'stopped');
});

test('locked Resume and Retry open access setup without starting a microphone or upload',async()=>{
  const f=fixture(()=>reply(200,{authorizationRequired:true,authorized:false,configured:true}));
  await f.run('refreshStatus()');f.run('liveController={state:"paused",snapshot(){return {state:"paused",pending:1};},elapsedMs(){return 0;},resume(){throw new Error("Must not resume");},retryPending(){throw new Error("Must not retry");}}');
  await f.run('handleAction("live-resume",{})');await f.run('handleAction("live-retry",{})');assert.match(f.elements.get('#dialog').innerHTML,/access-form/);assert.equal(f.requests.length,1);
});

const directStream='https://aster-api-000000000000.europe-west2.run.app/api/ask/stream';
test('a hosted answer stream uses only the canonical endpoint and forces CORS without cookies or redirects',async()=>{
  const f=fixture(path=>reply(200,path==='/api/status'?{authorizationRequired:true,authorized:true,configured:true}:{}),{cachedToken:token,streamMeta:directStream});
  await f.run('refreshStatus()');await f.run('authorizedFetch("/api/ask/stream",{method:"POST",credentials:"include",redirect:"follow",mode:"same-origin",headers:{"Content-Type":"application/json"},body:"{\\"question\\":\\"Useful idea?\\"}"})');
  const request=f.requests[1];assert.equal(request.path,directStream);assert.equal(request.options.credentials,'omit');assert.equal(request.options.redirect,'error');assert.equal(request.options.mode,'cors');
  assert.deepEqual(request.options.headers,{'Content-Type':'application/json','X-Aster-Token':token,'X-Aster-Owner':owner});assert.equal(request.options.body,'{"question":"Useful idea?"}');
});

test('stream metadata never reroutes setup, status, pairing, transcription or a non-POST stream',async()=>{
  const f=fixture(path=>reply(200,path==='/api/status'?{authorizationRequired:true,authorized:true,configured:true}:{}),{cachedToken:token,streamMeta:directStream});
  await f.run('refreshStatus()');
  for(const path of ['/api/auth/session','/api/pair/owner','/api/pair/claim','/api/pair/publish','/api/transcribe/segment','/api/ask'])await f.run(`authorizedFetch(${JSON.stringify(path)},{method:"POST"})`);
  await f.run('authorizedFetch("/api/ask/stream",{method:"GET"})');
  assert.ok(f.requests.every(request=>request.path.startsWith('/api/')));assert.ok(f.requests.every(request=>request.options.credentials==='same-origin'));
});

test('untrusted or malformed hosted metadata falls back to same-origin streaming',async()=>{
  for(const streamMeta of ['https://example.com/api/ask/stream',directStream+'?destination=other',directStream+'#part',directStream.replace('https://','https://user@'),directStream.replace('.app/','.app:443/'),{},null]){
    const f=fixture(path=>reply(200,path==='/api/status'?{authorizationRequired:true,authorized:true,configured:true}:{}),{cachedToken:token,streamMeta});
    await f.run('refreshStatus()');await f.run('authorizedFetch("/api/ask/stream",{method:"POST",headers:{"Content-Type":"application/json"}})');
    assert.equal(f.requests[1].path,'/api/ask/stream');assert.equal(f.requests[1].options.credentials,'same-origin');assert.equal(f.requests[1].options.headers['X-Aster-Owner'],owner);
  }
});

test('local streaming stays relative even when a canonical hosted meta setting is present',async()=>{
  const f=fixture(path=>reply(200,path==='/api/status'?{configured:true,token:'local-server-token'}:{}),{streamMeta:directStream});
  await f.run('refreshStatus()');await f.run('authorizedFetch("/api/ask/stream",{method:"POST",headers:{"X-Aster-Token":status.token}})');
  assert.equal(f.requests[1].path,'/api/ask/stream');assert.equal(f.requests[1].options.credentials,'same-origin');assert.equal(f.requests[1].options.headers['X-Aster-Token'],'local-server-token');
});

test('a direct stream 401 locks the same scoped session without retry or changing saved memory',async()=>{
  const f=fixture(path=>reply(path===directStream?401:200,path==='/api/status'?{authorizationRequired:true,authorized:true,configured:true}:{}),{cachedToken:token,streamMeta:directStream});
  await f.run('refreshStatus()');f.run('memories=[{id:"kept",text:"Saved note"}]');await f.run('authorizedFetch("/api/ask/stream",{method:"POST"})');
  assert.equal(f.requests.filter(request=>request.path===directStream).length,1);assert.equal(f.run('status.authorized'),false);assert.equal(f.session.getItem('aster.companion-session.v1'),null);assert.equal(f.run('memories[0].text'),'Saved note');
});
