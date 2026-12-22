import test from 'node:test';
import assert from 'node:assert/strict';
import {getEventListeners} from 'node:events';
import {WearerAssistant, assistantTextPages, assistantSources, assistantSavedText, assistantEvents, assistantView, assistantViewHTML, deviceStreamEndpoint, assistantFollowUp} from '../wearer-assistant.js';

const id='12345678-1234-4234-8234-123456789001', id2='12345678-1234-4234-8234-123456789002';
const direct='https://aster-api-000000000000.europe-west2.run.app/api/device/ask/stream';
const info=(saved=[],version=0)=>({enabled:true,configured:true,saved,limit:5,version});
const json=(body,status=200)=>new Response(JSON.stringify(body),{status,headers:{'Content-Type':'application/json'}});
const stream=(events)=>new Response(events.map(event=>`data: ${JSON.stringify(event)}\n\n`).join(''),{headers:{'Content-Type':'text/event-stream'}});
const done=(answer='A useful answer',sources=[])=>stream([{type:'status',message:'Thinking'},{type:'delta',text:answer},{type:'done',answer,sources}]);
const deferred=()=>{let resolve,reject;const promise=new Promise((ok,no)=>{resolve=ok;reject=no;});return {promise,resolve,reject};};
const tick=()=>new Promise(resolve=>setImmediate(resolve));
function metadataClock(){
  let now=0,sequence=0;const pending=new Map(),scheduled=[];
  return {pending,scheduled,setTimeout(callback,delay){const handle=++sequence;scheduled.push(delay);pending.set(handle,{callback,at:now+delay});return handle;},
    clearTimeout(handle){pending.delete(handle);},advance(milliseconds){now+=milliseconds;for(const [handle,timer] of [...pending])if(timer.at<=now){pending.delete(handle);timer.callback();}}};
}
async function harness(handler=()=>done(),options={}){
  const calls=[],events=[];let token='d'.repeat(64),revoked=0,ready=0,ids=0;
  const assistant=new WearerAssistant({getToken:()=>token,idFactory:()=>[id,id2][ids++],onChange:state=>events.push(state.phase),onRevoke:()=>revoked++,onReady:()=>ready++,
    fetchImpl:async(path,request)=>{calls.push({path,request});return path==='/api/device/assistant'?json(info()):handler(path,request,calls);},...options});
  await assistant.load();return {assistant,calls,events,token:value=>{token=value;},revoked:()=>revoked,ready:()=>ready};
}
async function answer(client,question='What matters?'){client.assistant.compose();client.assistant.setQuestion(question);await client.assistant.ask();}

test('launch and asking operate without any companion state, heartbeat, owner or provider credentials',async()=>{
  const client=await harness();assert.equal(client.assistant.state.phase,'home');assert.equal(client.calls.length,1);
  await answer(client);assert.equal(client.assistant.state.phase,'answer');assert.equal(client.ready(),1);
  assert.deepEqual(client.calls.map(call=>call.path),['/api/device/assistant','/api/device/ask/stream']);
  const ask=client.calls[1];assert.deepEqual(JSON.parse(ask.request.body),{mode:'context',question:'What matters?',speed:'quick',useSaved:false});
  for(const call of client.calls)assert.deepEqual(Object.keys(call.request.headers).sort(),call.request.body?['Content-Type','X-Aster-Device']:['X-Aster-Device']);
});

test('hosted streaming has an exact single credential destination, no cookies and no redirect following',async()=>{
  const client=await harness(()=>done(),{streamEndpoint:direct});await answer(client);
  assert.equal(client.calls[1].path,direct);assert.equal(client.calls[1].request.credentials,'omit');assert.equal(client.calls[1].request.redirect,'error');assert.equal(client.calls[1].request.mode,'cors');
  assert.equal(client.calls[0].path,'/api/device/assistant');assert.equal(client.calls[0].request.credentials,'same-origin');
});

test('untrusted stream config cannot reroute even the device stream or any other request',async()=>{
  for(const invalid of [direct+'/',direct+'?x=1',direct+'#x',direct.replace('https:','http:'),direct.replace('https://','https://user:pass@'),direct.replace('.app/','.app:443/'),direct.replace('/api/device/ask/stream','/api/auth/session'),direct.replace('aster-api-','other-api-'),direct.replace('.app/','.app./'),direct.replace('/api/','/%61pi/')]){
    assert.equal(deviceStreamEndpoint(invalid),null);const client=await harness(()=>done(),{streamEndpoint:invalid});await answer(client);assert.equal(client.calls[1].path,'/api/device/ask/stream');
  }
});

test('draft updates never ask, and saved context is default off and explicit opt-in',async()=>{
  const note={id,title:'My note',text:'Chosen memory'};
  const calls=[];const assistant=new WearerAssistant({getToken:()=>id,fetchImpl:async(path,request)=>{calls.push({path,request});return path==='/api/device/assistant'?json(info([note])):done();}});
  await assistant.load();assistant.compose('research');assistant.setQuestion('Draft');assistant.setQuestion('Committed draft');assert.equal(calls.length,1);assert.equal(assistant.state.useSaved,false);
  assistant.setUseSaved(true);await assistant.ask();assert.deepEqual(JSON.parse(calls[1].request.body),{mode:'research',question:'Committed draft',speed:'quick',useSaved:true});
  assistant.compose();assert.equal(assistant.state.useSaved,false);
});

test('empty questions and unconfigured AI never create paid asks',async()=>{
  const client=await harness();client.assistant.compose();client.assistant.setQuestion('  ');await client.assistant.ask();assert.equal(client.calls.length,1);
  client.assistant.state.configured=false;client.assistant.setQuestion('Hello');await client.assistant.ask();assert.equal(client.calls.length,1);assert.match(client.assistant.state.notice,/not ready/);
});

test('one explicit ask is in flight and cancellation keeps the draft while ignoring late completion',async()=>{
  const gate=deferred();const client=await harness(()=>gate.promise);client.assistant.compose();client.assistant.setQuestion('Keep this question');const pending=client.assistant.ask();await tick();
  await client.assistant.ask();assert.equal(client.calls.length,2);assert.equal(client.assistant.state.phase,'working');client.assistant.back();assert.equal(client.calls[1].request.signal.aborted,true);
  gate.resolve(done('Too late'));await pending;assert.equal(client.assistant.state.phase,'compose');assert.equal(client.assistant.state.question,'Keep this question');assert.equal(client.assistant.state.result,null);assert.equal(client.assistant.state.pendingResult.complete,false);assert.equal(client.ready(),0);
});

test('failed, incomplete or trailing-invalid streams cannot become saveable',async()=>{
  for(const response of [stream([{type:'delta',text:'Partial'}]),stream([{type:'done',answer:'Finished?'},{type:'delta',text:'invalid after done'}]),stream([{type:'error',error:{message:'Unavailable'}}]),new Response('data: {bad}\n\n',{headers:{'Content-Type':'text/event-stream'}}),json({answer:'not SSE'})]){
    const client=await harness(()=>response);await answer(client,'Retry deliberately');assert.equal(client.assistant.state.phase,'compose');assert.equal(client.assistant.state.result,null);assert.equal(client.assistant.state.pendingResult.complete,false);await client.assistant.save();assert.equal(client.calls.length,2);assert.equal(client.ready(),0);assert.equal(client.assistant.state.question,'Retry deliberately');
  }
});

test('SSE parsing preserves split UTF-8 updates and releases the reader',async()=>{
  const data=new TextEncoder().encode('data: {"type":"delta","text":"🌱"}\n\ndata: {"type":"done","answer":"🌱"}\n\n');let cursor=0,released=false;const events=[];
  await assistantEvents({read:async()=>cursor<data.length?{done:false,value:data.slice(cursor,cursor+=1)}:{done:true},releaseLock:()=>{released=true;}},event=>events.push(event));
  assert.equal(events[0].text,'🌱');assert.equal(events[1].answer,'🌱');assert.equal(released,true);
});

test('hidden capture aborts the ask and resume only revalidates the scope without paid replay',async()=>{
  const gate=deferred();const client=await harness(()=>gate.promise);client.assistant.compose();client.assistant.setQuestion('My draft');const pending=client.assistant.ask();await tick();client.assistant.suspend();
  assert.equal(client.calls[1].request.signal.aborted,true);await client.assistant.resume();assert.equal(client.assistant.state.phase,'compose');assert.equal(client.assistant.state.question,'My draft');assert.equal(client.calls.filter(call=>call.path.includes('ask')).length,1);
  gate.resolve(done());await pending;assert.equal(client.assistant.state.phase,'compose');assert.equal(client.ready(),0);
});

test('legacy scope requires a deliberate new connection without treating it as revoked',async()=>{
  let revoked=0;const assistant=new WearerAssistant({getToken:()=>id,onRevoke:()=>revoked++,fetchImpl:async()=>json({error:{code:'assistant_pair_required'}},403)});
  await assistant.load();assert.equal(assistant.state.phase,'legacy');assert.equal(revoked,0);assert.match(assistant.state.notice,/saved notes stay/);assert.equal(assistantView(assistant).controls[0].action,'reconnect');
});

test('current revoked scope calls revoke once and clears local saved access',async()=>{
  const client=await harness(()=>json({error:{code:'device_revoked'}},401));await answer(client);assert.equal(client.revoked(),1);assert.equal(client.assistant.state.saved.length,0);assert.equal(client.ready(),0);
});

test('an aborted old 401 cannot revoke a newer scope after resume or new pairing',async()=>{
  const old=deferred();let count=0,token=id,revoked=0;
  const assistant=new WearerAssistant({getToken:()=>token,onRevoke:()=>revoked++,fetchImpl:async()=>++count===1?old.promise:json(info())});
  const pending=assistant.load();await tick();assistant.suspend();token=id2;await assistant.resume();old.resolve(json({error:{code:'device_revoked'}},401));await pending;
  assert.equal(assistant.state.phase,'home');assert.equal(assistant.state.enabled,true);assert.equal(revoked,0);
});

test('save retry reuses one UUID and payload; duplicate native Save is not another write',async()=>{
  let writes=0;const gate=deferred();const client=await harness((path,request)=>path.endsWith('/save')?++writes===1?gate.promise:json({...info([{id,title:'What matters?',text:JSON.parse(request.body).text}],1),id}):done());
  await answer(client);const pending=client.assistant.save();await tick();await client.assistant.save();assert.equal(writes,1);gate.reject(new Error('Unknown delivery'));await pending;
  const first=client.calls.find(call=>call.path.endsWith('/save')).request.body;assert.equal(client.calls.at(-1).path,'/api/device/assistant');await client.assistant.save();assert.equal(writes,2);assert.equal(client.calls.at(-1).request.body,first);assert.equal(client.assistant.state.result.saved,true);assert.equal(client.assistant.state.undo.kind,'save');
});

test('Save then Undo then explicit Save uses a new UUID instead of resurrecting a tombstone',async()=>{
  const saved=new Map();let version=0;const client=await harness((path,request)=>{
    const body=JSON.parse(request.body);if(path.endsWith('/save')){saved.set(body.requestId,{id:body.requestId,title:body.title,text:body.text});return json({...info([...saved.values()],++version),id:body.requestId});}
    if(path.endsWith('/delete')){saved.delete(body.id);return json(info([...saved.values()],++version));}return done();
  });await answer(client);await client.assistant.save();assert.equal(client.assistant.state.result.saveId,id);await client.assistant.undo();assert.equal(client.assistant.state.result.saveId,null);await client.assistant.save();assert.equal(client.assistant.state.result.saveId,id2);assert.equal(saved.size,1);assert.ok(saved.has(id2));
});

test('save cannot claim success if the server response omits the saved note',async()=>{
  const client=await harness(path=>path.endsWith('/save')?json({...info([],1),id}):done());await answer(client);await client.assistant.save();assert.equal(client.assistant.state.result.saved,false);assert.equal(client.assistant.state.undo,null);assert.match(client.assistant.state.notice,/not kept/);
});

test('UTF-8 save limit and full workspace are explicit and never silently clip',async()=>{
  const client=await harness(()=>done('🌱'.repeat(1600)));await answer(client);assert.match(client.assistant.saveReason(),/6 KB/);await client.assistant.save();assert.equal(client.calls.length,2);assert.equal(client.assistant.state.result.answer,'🌱'.repeat(1600));
  client.assistant.state.result.answer='Small';client.assistant.state.saved=Array.from({length:5},(_,index)=>({id:`12345678-1234-4234-8234-12345678900${index}`,title:'Title',text:'Text'}));assert.match(client.assistant.saveReason(),/full/);await client.assistant.save();assert.equal(client.calls.length,2);
});

test('Delete and Undo use the selected stable note ID even after a list refresh',async()=>{
  const note={id,title:'One',text:'Text'},other={id:id2,title:'Two',text:'Text2'};let saved=[note,other],version=0;const calls=[];
  const assistant=new WearerAssistant({getToken:()=>id,fetchImpl:async(path,request)=>{calls.push({path,request});if(path.endsWith('/delete')){assert.deepEqual(JSON.parse(request.body),{id});saved=[other];version++;}if(path.endsWith('/restore')){assert.deepEqual(JSON.parse(request.body),{id});saved=[note,other];version++;}return json(info(saved,version));}});
  await assistant.load();await assistant.showSaved();assistant.readNote();await assistant.deleteNote();assert.equal(assistant.state.phase,'saved');assert.equal(assistant.state.undo.kind,'delete');await assistant.undo();assert.equal(assistant.state.saved[0].id,id);assert.equal(assistant.state.undo,null);
});

test('a selected note removed by another device resumes to Saved safely',async()=>{
  let saved=[{id,title:'One',text:'Text'}];const assistant=new WearerAssistant({getToken:()=>id,fetchImpl:async()=>json(info(saved))});await assistant.load();await assistant.showSaved();assistant.readNote();saved=[];assistant.suspend();await assistant.resume();assert.equal(assistant.state.phase,'saved');assert.match(assistant.state.notice,/no longer/);assert.ok(!assistantView(assistant).controls.some(control=>control.action==='delete'));
});

test('transient resume failure and retry return to the completed answer and page',async()=>{
  let fail=false;const client=await harness(()=>done(),{fetchImpl:async(path)=>path==='/api/device/assistant'?fail?Promise.reject(new Error('Offline')):json(info()):done('Long answer '.repeat(50))});await answer(client);client.assistant.move(1);const page=client.assistant.state.page;fail=true;client.assistant.suspend();await client.assistant.resume();assert.equal(client.assistant.state.phase,'setup-error');fail=false;await client.assistant.resume();assert.equal(client.assistant.state.phase,'answer');assert.equal(client.assistant.state.page,page);assert.equal(client.assistant.state.result.complete,true);
});

test('maximum Unicode saved title, multiline titles and exact page text round trip',async()=>{
  for(const title of ['🌱'.repeat(120),('q\n').repeat(40),'q\u2028'.repeat(40)]){
    const note={id,title,text:'Complete saved text'};const assistant=new WearerAssistant({getToken:()=>id,fetchImpl:async()=>json(info([note]))});await assistant.load();await assistant.showSaved();const preview=assistantView(assistant).copy;assert.ok(preview.split(/\r\n|[\r\n\u0085\u2028\u2029]/).length<=4);assistant.readNote();assert.equal(assistant.notePages().map(page=>page.copy).join(''),title+note.text);
  }
});

test('paging preserves every Unicode character and forced newline without overflowing four explicit lines',()=>{
  for(const text of ['🌱'.repeat(500),('A\r\nB\u2028C\u2029D\n').repeat(50),'word '.repeat(300)]){
    const pages=assistantTextPages(text);assert.equal(pages.join(''),text);assert.ok(pages.every(page=>page.length<=150&&page.split(/\r\n|[\r\n\u0085\u2028\u2029]/).length<=4));assert.ok(pages.every(page=>!/[\uD800-\uDBFF]$/.test(page)&&!page.endsWith('\r')));
  }
});

test('HTML is escaped, sources are safe plain text and native focus stops are bounded',async()=>{
  const sources=assistantSources([{title:'<img onerror=x>',url:'https://example.com/a'},{url:'javascript:alert(1)'},{url:'https://user:pass@example.com'},{url:'https://example.com/a'}]);assert.equal(sources.length,1);assert.match(assistantSavedText('Answer',sources),/https:\/\/example.com\/a/);
  const client=await harness(()=>done('<script>alert(1)</script>',sources));await answer(client);for(const phase of ['home','answer','saved','working','legacy']){client.assistant.state.phase=phase;const view=assistantView(client.assistant);assert.ok(view.controls.length+1<=6);const html=assistantViewHTML(view);assert.ok(!html.includes('<script>'));assert.ok(!html.includes('<img'));assert.ok(!html.includes('onclick='));}
});

test('home, cancel and Back retain draft but never automatically replay a paid ask',async()=>{
  const client=await harness();client.assistant.compose('research');client.assistant.setQuestion('Keep draft');client.assistant.back();assert.equal(client.assistant.state.phase,'home');client.assistant.compose('research',{preserve:true});assert.equal(client.assistant.state.question,'Keep draft');assert.equal(client.calls.length,1);
});

test('Home during an uncertain note write drops older Undo and refreshes without replaying the mutation',async()=>{
  const gate=deferred();let saved=[],version=0;const calls=[];
  const assistant=new WearerAssistant({getToken:()=>id,idFactory:()=>id,fetchImpl:async(path,request)=>{
    calls.push({path,request});if(path.endsWith('/save')){const body=JSON.parse(request.body);saved=[{id:body.requestId,title:body.title,text:body.text}];version=2;return gate.promise;}return path.includes('ask')?done():json(info(saved,version));
  }});
  await assistant.load();assistant.compose();assistant.setQuestion('Question');await assistant.ask();assistant.state.undo={kind:'delete',id:id2,version:1};const pending=assistant.save();await tick();assistant.home();await tick();
  assert.equal(assistant.state.undo,null);assert.equal(assistant.state.phase,'home');assert.equal(assistant.state.saved.length,1);assert.equal(calls.filter(call=>call.path.endsWith('/save')).length,1);assert.equal(calls.at(-1).path,'/api/device/assistant');
  gate.resolve(json({...info(saved,version),id}));await pending;assert.equal(assistant.state.undo,null);assert.equal(assistant.state.phase,'home');
});

test('follow-up sends one bounded completed turn, leaves the completed answer intact and starts saved context off',async()=>{
  const client=await harness(()=>done('Previous answer',[{title:'Source',url:'https://example.com/path'}]));await answer(client,'Previous question');const previous=client.assistant.state.result;
  client.assistant.state.useSaved=true;client.assistant.followUp();assert.equal(client.assistant.state.phase,'compose');assert.equal(client.assistant.state.result,previous);assert.equal(client.assistant.state.useSaved,false);assert.equal(client.assistant.state.question,'');
  client.assistant.setQuestion('Why?');await client.assistant.ask();const payload=JSON.parse(client.calls.at(-1).request.body);
  assert.deepEqual(payload,{mode:'context',question:'Why?',speed:'quick',useSaved:false,followUp:{question:'Previous question',answer:'Previous answer',mode:'context',sources:[{title:'Source',url:'https://example.com/path'}]}});
  assert.notEqual(client.assistant.state.result,previous);assert.equal(client.assistant.state.result.question,'Why?');assert.equal(client.assistant.state.followUp,null);assert.equal(client.assistant.state.pendingResult,null);assert.equal(client.assistant.state.result.saved,false);assert.equal(client.assistant.state.result.saveId,null);
});

test('Unicode codepoint and UTF-8 follow-up limits do not split characters and report excerpts',()=>{
  for(const symbol of ['a','中','🌱']){
    const reference=assistantFollowUp({complete:true,question:symbol.repeat(2000),answer:symbol.repeat(8000),mode:'research',sources:[]});
    assert.equal(reference.clipped,true);assert.ok(Array.from(reference.followUp.question).length<=500);assert.ok(new TextEncoder().encode(reference.followUp.question).length<=1500);assert.ok(Array.from(reference.followUp.answer).length<=1600);assert.ok(new TextEncoder().encode(reference.followUp.answer).length<=4800);
    assert.ok(!/[\uD800-\uDBFF]$/.test(reference.followUp.question));assert.ok(!/[\uD800-\uDBFF]$/.test(reference.followUp.answer));
  }
  const clean=assistantFollowUp({complete:true,question:'Short question',answer:'Short answer',mode:'context',sources:[]});assert.equal(clean.clipped,false);
});

test('follow-up sanitizes unsupported controls and lone surrogates while omitting unsuitable references',()=>{
  const result={complete:true,question:'Question\u0080\uD800',answer:'Answer\u0000\u009F\uDC00\n',mode:'research',sources:[
    {title:'Bad credentials',url:'https://user:pass@example.com/'},{title:'Backslash',url:'https://example.com\\bad'},
    {title:'Long URL',url:'https://example.com/'+('a'.repeat(512))},{title:'Unicode',url:'https://example.com/🌱'},
    {title:'Source\u0080\u009F\n\t title',url:'https://example.com/one'},{title:'🌱'.repeat(120),url:'https://example.com/two'},
    {title:'Ignored third',url:'https://example.com/three'}]};
  const reference=assistantFollowUp(result);assert.equal(reference.clipped,true);assert.equal(reference.followUp.sources.length,2);assert.equal(reference.followUp.sources[0].title,'Source title');
  assert.ok(!/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F-\u009F]/.test(reference.followUp.question+reference.followUp.answer));
  for(const source of reference.followUp.sources){assert.deepEqual(Object.keys(source).sort(),['title','url']);assert.ok(Array.from(source.title).length<=80);assert.ok(new TextEncoder().encode(source.title).length<=240);assert.ok(!/[\r\n\u0085\u2028\u2029]/.test(source.title));assert.ok(/^[\x21-\x7E]+$/.test(source.url));assert.ok(new TextEncoder().encode(source.url).length<=512);}
});

test('Back from a follow-up composer keeps the exact answer/page and draft with a Resume action',async()=>{
  const client=await harness(()=>done('Long answer '.repeat(70)));await answer(client);client.assistant.move(2);const previous=client.assistant.state.result,page=client.assistant.state.page;
  client.assistant.followUp();client.assistant.setQuestion('What does that mean?');const context=client.assistant.state.followUp;client.assistant.back();assert.equal(client.assistant.state.phase,'answer');assert.equal(client.assistant.state.result,previous);assert.equal(client.assistant.state.page,page);assert.equal(client.assistant.state.question,'What does that mean?');assert.ok(assistantView(client.assistant).controls.some(control=>control.label==='Resume follow-up'));
  client.assistant.followUp();assert.equal(client.assistant.state.question,'What does that mean?');assert.equal(client.assistant.state.followUp,context);assert.equal(client.calls.length,2);
});

test('cancelled follow-up never replaces the completed answer when a late response arrives',async()=>{
  const gate=deferred();let asks=0;const client=await harness(()=>++asks===1?done('Original answer '.repeat(40)):gate.promise);await answer(client);client.assistant.move(1);const previous=client.assistant.state.result,page=client.assistant.state.page;
  client.assistant.followUp();client.assistant.setQuestion('Explain');const pending=client.assistant.ask();await tick();assert.equal(client.assistant.state.result,previous);assert.equal(client.assistant.state.pendingResult.complete,false);client.assistant.back();assert.equal(client.assistant.state.phase,'answer');assert.equal(client.assistant.state.page,page);
  gate.resolve(done('Late replacement'));await pending;assert.equal(client.assistant.state.result,previous);assert.equal(client.assistant.state.question,'Explain');assert.equal(client.ready(),1);assert.equal(client.calls.filter(call=>call.path.includes('/ask')).length,2);
});

test('a failed or incomplete follow-up returns to its completed answer and preserves context and draft',async()=>{
  for(const failure of [stream([{type:'delta',text:'Partial'}]),stream([{type:'error',error:{message:'Fictional failure'}}]),stream([{type:'done',answer:'Invalid completion'},{type:'delta',text:'Trailing invalid'}])]){
    let asks=0;const client=await harness(()=>++asks===1?done('Prior answer '.repeat(30)):failure);await answer(client);client.assistant.move(1);const previous=client.assistant.state.result,page=client.assistant.state.page;
    client.assistant.followUp();client.assistant.setQuestion('Follow-up draft');const reference=client.assistant.state.followUp;await client.assistant.ask();assert.equal(client.assistant.state.phase,'answer');assert.equal(client.assistant.state.result,previous);assert.equal(client.assistant.state.page,page);assert.equal(client.assistant.state.question,'Follow-up draft');assert.equal(client.assistant.state.followUp,reference);assert.equal(client.assistant.state.pendingResult.complete,false);assert.ok(client.assistant.state.notice);assert.ok(assistantView(client.assistant).controls.some(control=>control.action==='save'));
  }
});

test('hide and scope revalidation retain prior answer/page and committed follow-up without any paid replay',async()=>{
  const gate=deferred();let asks=0;const client=await harness(()=>++asks===1?done('Original answer '.repeat(50)):gate.promise);await answer(client);client.assistant.move(3);const previous=client.assistant.state.result,page=client.assistant.state.page;
  client.assistant.followUp();client.assistant.setQuestion('Keep follow-up');const context=client.assistant.state.followUp;const pending=client.assistant.ask();await tick();client.assistant.suspend();await client.assistant.resume();assert.equal(client.assistant.state.phase,'answer');assert.equal(client.assistant.state.result,previous);assert.equal(client.assistant.state.page,page);assert.equal(client.assistant.state.followUp,context);assert.equal(client.assistant.state.question,'Keep follow-up');assert.match(client.assistant.state.notice,/paused/);assert.equal(client.calls.at(-1).path,'/api/device/assistant');
  gate.resolve(done('Late'));await pending;assert.equal(client.assistant.state.result,previous);assert.equal(client.calls.filter(call=>call.path.includes('/ask')).length,2);
});

test('Home Return to answer preserves continuation, whereas fresh Ask/Research clears it and saved opt-in',async()=>{
  const client=await harness(()=>done('Original answer '.repeat(40)));await answer(client);client.assistant.move(2);const previous=client.assistant.state.result,page=client.assistant.state.page;
  client.assistant.followUp();client.assistant.setQuestion('Draft');client.assistant.setUseSaved(true);client.assistant.home();assert.ok(assistantView(client.assistant).controls.some(control=>control.action==='return-answer'));assert.ok(assistantView(client.assistant).controls.length+1<=6);client.assistant.returnAnswer();assert.equal(client.assistant.state.result,previous);assert.equal(client.assistant.state.page,page);client.assistant.followUp();assert.equal(client.assistant.state.question,'Draft');
  for(const mode of ['context','research']){client.assistant.home();client.assistant.compose(mode);assert.equal(client.assistant.state.followUp,null);assert.equal(client.assistant.state.result,null);assert.equal(client.assistant.state.question,'');assert.equal(client.assistant.state.useSaved,false);}
});

test('Save after failed follow-up saves the prior completed answer, and new completion receives a fresh save identity',async()=>{
  const saved=new Map();let asks=0,version=0;const client=await harness((path,request)=>{
    if(path.endsWith('/save')){const body=JSON.parse(request.body);saved.set(body.requestId,{id:body.requestId,title:body.title,text:body.text});return json({...info([...saved.values()],++version),id:body.requestId});}
    if(path.endsWith('/delete')){saved.delete(JSON.parse(request.body).id);return json(info([...saved.values()],++version));}
    asks++;return asks===2?stream([{type:'error',error:{message:'Fictional error'}}]):done(asks===1?'Original complete answer':'New complete answer');
  });await answer(client,'Original question');client.assistant.followUp();client.assistant.setQuestion('Why?');await client.assistant.ask();await client.assistant.save();assert.match(saved.get(id).text,/Original complete answer/);assert.equal(saved.get(id).title,'Original question');
  client.assistant.followUp();await client.assistant.ask();assert.equal(client.assistant.state.result.saved,false);assert.equal(client.assistant.state.result.saveId,null);assert.equal(client.assistant.state.undo.id,id);await client.assistant.undo();assert.equal(client.assistant.state.result.saved,false);assert.equal(client.assistant.state.result.saveId,null);assert.equal(saved.size,0);await client.assistant.save();assert.equal(client.assistant.state.result.saveId,id2);assert.match(saved.get(id2).text,/New complete answer/);
});

test('scope revocation and explicit session reset clear completed answer, follow-up draft, context and Undo',async()=>{
  let revoked=false;const client=await harness(()=>revoked?json({error:{code:'device_revoked'}},401):done());await answer(client);client.assistant.followUp();client.assistant.setQuestion('Private draft');client.assistant.state.undo={kind:'save',id,version:0};revoked=true;await client.assistant.ask();
  for(const key of ['result','pendingResult','followUp','undo'])assert.equal(client.assistant.state[key],null);assert.equal(client.assistant.state.question,'');assert.equal(client.assistant.state.useSaved,false);assert.equal(client.revoked(),1);
  revoked=false;await client.assistant.load();await answer(client);client.assistant.followUp();client.assistant.setQuestion('Another private draft');client.assistant.clearSession();for(const key of ['result','pendingResult','followUp','undo'])assert.equal(client.assistant.state[key],null);assert.equal(client.assistant.state.question,'');
});

test('serialized request byte limit is checked locally and malformed current questions remain editable without paid requests',async()=>{
  const client=await harness();client.assistant.compose();for(const invalid of ['Bad\u0080question','Bad\u0000question','Bad\uD800question','Bad\uDC00question']){client.assistant.setQuestion(invalid);await client.assistant.ask();assert.equal(client.calls.length,1);assert.equal(client.assistant.state.question,invalid);assert.match(client.assistant.state.notice,/unsupported/);}
  client.assistant.setQuestion('a'.repeat(1999)+'🌱');assert.equal(client.assistant.state.question,'a'.repeat(1999));
  client.assistant.setQuestion('中'.repeat(2000));client.assistant.state.followUp={question:'\n'.repeat(500),answer:'\n'.repeat(1600),mode:'context',sources:[]};client.assistant.state.followUp.answer='\u0000'.repeat(1600);await client.assistant.ask();assert.equal(client.calls.length,1);assert.match(client.assistant.state.notice,/too large/);assert.equal(client.assistant.state.pendingResult.complete,false);
});

test('legacy capability reset emits a visible repair state instead of remaining on Loading',async()=>{
  const phases=[];const assistant=new WearerAssistant({getToken:()=>id,onChange:state=>phases.push(state.phase),fetchImpl:async()=>json({error:{code:'assistant_pair_required'}},403)});await assistant.load();assert.equal(phases.at(-1),'legacy');assert.equal(assistantView(assistant).controls[0].action,'reconnect');
});

test('follow-up search choice is explicit, independent of the preceding mode, and never reuses old sources as new evidence',async()=>{
  for(const origin of ['context','research'])for(const search of [false,true]){
    let asks=0;const client=await harness(()=>++asks===1?done('Prior complete answer',[{title:'Old source',url:'https://example.com/old'}]):done('New complete answer',[]));
    client.assistant.compose(origin);client.assistant.setQuestion('Original question');await client.assistant.ask();const previous=client.assistant.state.result;client.assistant.followUp();assert.equal(client.assistant.state.mode,origin);
    const count=client.calls.length;client.assistant.setWebSearch(search);client.assistant.setQuestion('Why?');assert.equal(client.calls.length,count);assert.equal(previous.mode,origin);assert.equal(client.assistant.state.followUp.mode,origin);assert.equal(client.assistant.state.useSaved,false);
    await client.assistant.ask();const payload=JSON.parse(client.calls.at(-1).request.body);assert.equal(payload.mode,search?'research':'context');assert.equal(payload.followUp.mode,origin);assert.deepEqual(payload.followUp.sources,[{title:'Old source',url:'https://example.com/old'}]);assert.equal(payload.speed,'quick');assert.equal(payload.useSaved,false);assert.equal(client.assistant.state.result.mode,search?'research':'context');assert.deepEqual(client.assistant.state.result.sources,[]);
  }
});

test('selected follow-up mode, reference, page and draft survive Back, cancellation, failure and suspension',async()=>{
  const gate=deferred();let asks=0,fail=false;const client=await harness(()=>++asks===1?done('Prior answer '.repeat(40)):fail?stream([{type:'error',error:{message:'Fictional failure'}}]):gate.promise);
  await answer(client);client.assistant.move(2);const previous=client.assistant.state.result,page=client.assistant.state.page;client.assistant.followUp();client.assistant.setWebSearch(true);client.assistant.setQuestion('Search this detail');const reference=client.assistant.state.followUp;
  client.assistant.back();client.assistant.followUp();assert.equal(client.assistant.state.mode,'research');assert.equal(client.assistant.state.question,'Search this detail');assert.equal(client.assistant.state.followUp,reference);
  const pending=client.assistant.ask();await tick();client.assistant.setWebSearch(false);assert.equal(client.assistant.state.mode,'research');client.assistant.back();gate.resolve(done('Late replacement'));await pending;assert.equal(client.assistant.state.result,previous);assert.equal(client.assistant.state.page,page);assert.equal(client.assistant.state.mode,'research');
  fail=true;client.assistant.followUp();await client.assistant.ask();assert.equal(client.assistant.state.phase,'answer');assert.equal(client.assistant.state.result,previous);assert.equal(client.assistant.state.pendingResult.complete,false);assert.equal(client.assistant.state.mode,'research');client.assistant.suspend();await client.assistant.resume();client.assistant.followUp();assert.equal(client.assistant.state.mode,'research');assert.equal(client.assistant.state.question,'Search this detail');assert.equal(client.assistant.state.followUp,reference);assert.equal(previous.mode,'context');
});

test('a failed web follow-up preserves prior Save and Undo identities',async()=>{
  let asks=0,version=0;const saved=new Map();const client=await harness((path,request)=>{
    if(path.endsWith('/save')){const body=JSON.parse(request.body);saved.set(body.requestId,{id:body.requestId,title:body.title,text:body.text});return json({...info([...saved.values()],++version),id:body.requestId});}
    if(path.endsWith('/delete')){saved.delete(JSON.parse(request.body).id);return json(info([...saved.values()],++version));}
    return ++asks===1?done('Prior complete answer'):stream([{type:'delta',text:'Partial research'},{type:'error',error:{message:'Search failed'}}]);
  });await answer(client,'Prior question');const previous=client.assistant.state.result;client.assistant.followUp();client.assistant.setWebSearch(true);client.assistant.setQuestion('Current web question');await client.assistant.ask();assert.equal(client.assistant.state.result,previous);await client.assistant.save();assert.equal(saved.get(id).title,'Prior question');assert.match(saved.get(id).text,/Prior complete answer/);assert.ok(!saved.get(id).text.includes('Partial research'));assert.equal(previous.mode,'context');await client.assistant.undo();assert.equal(saved.size,0);assert.equal(previous.saveId,null);assert.equal(client.assistant.state.mode,'research');client.assistant.followUp();assert.equal(client.assistant.state.mode,'research');
});

test('search choice is follow-up-only and fresh intents or revocation clear it safely',async()=>{
  let revoked=false;const client=await harness(()=>revoked?json({error:{code:'device_revoked'}},401):done());client.assistant.compose();client.assistant.setWebSearch(true);assert.equal(client.assistant.state.mode,'context');await answer(client);client.assistant.followUp();client.assistant.setWebSearch(true);client.assistant.home();client.assistant.compose();assert.equal(client.assistant.state.mode,'context');assert.equal(client.assistant.state.followUp,null);assert.equal(client.assistant.state.useSaved,false);
  await answer(client);client.assistant.followUp();client.assistant.setWebSearch(true);client.assistant.setQuestion('Private follow-up');revoked=true;await client.assistant.ask();assert.equal(client.assistant.state.mode,'context');assert.equal(client.assistant.state.followUp,null);assert.equal(client.assistant.state.question,'');assert.equal(client.assistant.state.result,null);
});

test('metadata fetch has one 12-second deadline and releases cancellation resources without revoking access',async()=>{
  const clock=metadataClock(),gate=deferred(),calls=[];let revoked=0;
  const assistant=new WearerAssistant({clock,getToken:()=>id,onRevoke:()=>revoked++,fetchImpl:(path,request)=>{calls.push({path,request});return gate.promise;}});
  const pending=assistant.load();assert.deepEqual(clock.scheduled,[12000]);clock.advance(11999);await tick();assert.equal(assistant.state.phase,'loading');assert.equal(calls[0].request.signal.aborted,false);
  clock.advance(1);await pending;assert.equal(assistant.state.phase,'setup-error');assert.equal(assistant.state.notice,'The connection check took too long. Your place is kept. Try again when ready.');assert.equal(assistant.state.enabled,false);assert.equal(revoked,0);
  assert.equal(calls.length,1);assert.equal(calls[0].path,'/api/device/assistant');assert.deepEqual(calls[0].request.headers,{'X-Aster-Device':id});assert.equal(calls[0].request.signal.aborted,true);assert.equal(clock.pending.size,0);assert.equal(getEventListeners(calls[0].request.signal,'abort').length,0);
  gate.resolve(json(info()));await tick();assert.equal(assistant.state.phase,'setup-error');assert.equal(assistant.state.enabled,false);
});

test('metadata deadline includes a hanging success or error JSON body and ignores its late contents',async()=>{
  for(const status of [200,401]){
    const clock=metadataClock(),body=deferred();let signal,revoked=0,parsed=0;
    const assistant=new WearerAssistant({clock,getToken:()=>id,onRevoke:()=>revoked++,fetchImpl:async(path,request)=>{signal=request.signal;return {ok:status===200,status,json:()=>{parsed++;return body.promise;}};}});
    const pending=assistant.load();await tick();assert.equal(parsed,1);clock.advance(12000);await pending;assert.equal(assistant.state.phase,'setup-error');assert.match(assistant.state.notice,/took too long/);assert.equal(signal.aborted,true);assert.equal(clock.pending.size,0);assert.equal(getEventListeners(signal,'abort').length,0);
    body.resolve(status===200?info():{error:{code:'device_revoked'}});await tick();assert.equal(revoked,0);assert.equal(assistant.state.phase,'setup-error');
  }
});

test('suspend, clear and a newer load settle ignored-abort metadata and remove the old deadline',async()=>{
  for(const action of ['suspend','clear','new-load']){
    const clock=metadataClock(),gate=deferred(),signals=[];let reads=0;
    const assistant=new WearerAssistant({clock,getToken:()=>id,fetchImpl:(path,request)=>{signals.push(request.signal);return ++reads===1?gate.promise:Promise.resolve(json(info()));}});
    let settled=false;const old=assistant.load().then(()=>{settled=true;});await tick();
    if(action==='suspend')assistant.suspend();else if(action==='clear')assistant.clearSession();else await assistant.load();
    await tick();assert.equal(settled,true);await old;assert.equal(signals[0].aborted,true);assert.equal(getEventListeners(signals[0],'abort').length,0);assert.equal(clock.pending.size,0);
    clock.advance(12000);assert.notEqual(assistant.state.phase,'setup-error');gate.resolve(json(info([{id,title:'Stale note',text:'Old response'}])));await tick();assert.equal(assistant.state.saved.length,0);assert.equal(assistant.state.phase,action==='new-load'?'home':'loading');
  }
});

test('normal metadata outcomes remove the deadline and abort listener, including malformed JSON and schema',async()=>{
  for(const outcome of [()=>json(info()),()=>Promise.reject(new Error('Offline')),()=>new Response('{bad',{status:200}),()=>json({enabled:true,configured:true,saved:'bad'}),()=>json({error:{code:'temporary_error'}},503)]){
    const clock=metadataClock();let signal;
    const assistant=new WearerAssistant({clock,getToken:()=>id,fetchImpl:(path,request)=>{signal=request.signal;return outcome();}});await assistant.load();assert.equal(clock.pending.size,0);assert.equal(getEventListeners(signal,'abort').length,0);
    const phase=assistant.state.phase;clock.advance(12000);assert.equal(assistant.state.phase,phase);assert.ok(['home','setup-error'].includes(phase));assert.doesNotMatch(assistant.state.notice,/took too long/);
  }
});

test('timeout preserves the complete answer, page, saved identity, follow-up mode and committed draft through manual recovery',async()=>{
  const clock=metadataClock(),gate=deferred(),saved=[];let reads=0,stall=false;const calls=[];
  const assistant=new WearerAssistant({clock,getToken:()=>id,idFactory:()=>id,fetchImpl:(path,request)=>{
    calls.push({path,request});if(path==='/api/device/assistant'){reads++;return stall?gate.promise:json(info(saved,1));}
    if(path.endsWith('/save')){const body=JSON.parse(request.body);saved.push({id:body.requestId,title:body.title,text:body.text});return json({...info(saved,1),id});}return done('Long answer '.repeat(35));
  }});
  await assistant.load();assistant.compose();assistant.setQuestion('Original');await assistant.ask();assistant.move(2);await assistant.save();const result=assistant.state.result,page=assistant.state.page,undo=assistant.state.undo;
  assistant.followUp();assistant.setWebSearch(true);assistant.setQuestion('Keep this web follow-up');assistant.setUseSaved(true);const reference=assistant.state.followUp;stall=true;assistant.suspend();const check=assistant.resume();clock.advance(12000);await check;
  assert.equal(assistant.state.phase,'setup-error');assert.equal(assistant.state.result,result);assert.equal(result.saveId,id);assert.equal(result.saved,true);assert.equal(assistant.state.undo,undo);assert.equal(assistant.state.page,page);assert.equal(assistant.state.question,'Keep this web follow-up');assert.equal(assistant.state.mode,'research');assert.equal(assistant.state.useSaved,true);assert.equal(assistant.state.followUp,reference);
  stall=false;await assistant.resume();assert.equal(assistant.state.phase,'compose');assert.equal(assistant.state.result,result);assert.equal(assistant.state.page,page);assert.equal(assistant.state.followUp,reference);assert.equal(assistant.state.mode,'research');assert.equal(assistant.state.question,'Keep this web follow-up');assert.equal(assistant.state.undo,undo);assert.equal(reads,3);assert.equal(clock.pending.size,0);assert.equal(calls.filter(call=>call.path.includes('/ask')).length,1);assert.equal(calls.filter(call=>call.path.endsWith('/save')).length,1);
  gate.resolve(json(info([],99)));await tick();assert.equal(assistant.state.result,result);assert.equal(result.saved,true);assert.equal(assistant.state.saved[0].id,id);
});

test('timed-out fetch auth failure cannot revoke the recovered scope or clear its new draft',async()=>{
  const clock=metadataClock(),old=deferred();let token=id,reads=0,revoked=0;
  const assistant=new WearerAssistant({clock,getToken:()=>token,onRevoke:()=>revoked++,fetchImpl:()=>++reads===1?old.promise:json(info())});
  const check=assistant.load();clock.advance(12000);await check;token=id2;await assistant.load();assistant.compose();assistant.setQuestion('New scope draft');old.resolve(json({error:{code:'device_revoked'}},401));await tick();
  assert.equal(revoked,0);assert.equal(assistant.state.phase,'compose');assert.equal(assistant.state.question,'New scope draft');assert.equal(assistant.state.enabled,true);assert.equal(clock.pending.size,0);
});

test('metadata deadline does not impose a timeout or retry on paid asks or note writes',async()=>{
  const clock=metadataClock(),ask=deferred(),save=deferred();const calls=[];
  const client=await harness(()=>done(),{clock,fetchImpl:(path,request)=>{calls.push({path,request});return path==='/api/device/assistant'?json(info()):path.includes('/ask')?ask.promise:save.promise;}});
  client.assistant.compose();client.assistant.setQuestion('Explicit question');const asking=client.assistant.ask();assert.equal(clock.pending.size,0);clock.advance(12000);assert.equal(client.assistant.state.phase,'working');assert.equal(calls.length,2);ask.resolve(done());await asking;
  const saving=client.assistant.save();assert.equal(clock.pending.size,0);clock.advance(12000);assert.equal(client.assistant.state.busy,true);assert.equal(calls.length,3);save.resolve(json({...info([{id,title:'Explicit question',text:'Saved'}],1),id}));await saving;assert.equal(client.assistant.state.result.saved,true);assert.deepEqual(clock.scheduled,[12000]);
});
