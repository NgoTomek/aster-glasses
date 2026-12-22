import test from 'node:test';
import assert from 'node:assert/strict';
import {PairingClient} from '../pairing-client.js';

const clone=value=>structuredClone(value);
const deferred=()=>{let resolve,reject;const promise=new Promise((yes,no)=>{resolve=yes;reject=no;});return {promise,resolve,reject};};
const flush=async()=>{for(let i=0;i<12;i++)await Promise.resolve();};
const TOKEN='test-private-local-token';
function fixture({onCommand,fetchHook,storage,display:initialDisplay,onStatus}={}){
  let display=initialDisplay??{kind:'home',label:'What do you need?',copy:'Selected screen',page:0,total:1,
    selectLabel:'Understand',selectDisabled:false,previousDisabled:true,nextDisabled:true};
  const calls=[],handled=[],statuses=[],pending=new Map(),commands=[];let timerId=0,serverVersion=1,serverDisplay=null;
  const values=new Map(),store=storage??{getItem(key){return values.get(key)??null;},setItem(key,value){values.set(key,value);}};
  const setTimeoutImpl=(fn,delay)=>{const id=++timerId;pending.set(id,{fn,delay});return id;};
  const clearTimeoutImpl=id=>pending.delete(id);
  const defaultResponse=call=>{
    if(call.path==='/api/pair/owner'){serverDisplay=clone(call.body.display);return {version:serverVersion,connection:'waiting',sessionId:'session',devices:[]};}
    if(call.path==='/api/pair/claim')return {version:serverVersion,connection:'connected'};
    if(call.path==='/api/pair/publish'){
      assert.equal(call.body.version,serverVersion,'Each publication must use the last acknowledged version.');
      if(JSON.stringify(call.body.display)!==JSON.stringify(serverDisplay)){serverVersion++;serverDisplay=clone(call.body.display);}
      return {version:serverVersion,connection:'connected'};
    }
    if(call.path==='/api/pair/commands?wait=1'){
      const next=commands.shift();return {commands:next?[{expectedVersion:serverVersion,...next}]:[]};
    }
    if(call.path==='/api/pair/ack'){
      assert.equal(call.body.version,serverVersion);
      if(JSON.stringify(call.body.display)!==JSON.stringify(serverDisplay)){serverVersion++;serverDisplay=clone(call.body.display);}
      return {commandId:call.body.commandId,status:'acknowledged',version:serverVersion,result:call.body.result};
    }
    if(call.path==='/api/pair/revoke')return {revoked:true};
    throw new Error(`Unexpected path ${call.path}`);
  };
  const fetchImpl=async(path,options)=>{
    const call={path,method:options.method,headers:clone(options.headers),body:options.body?JSON.parse(options.body):undefined,signal:options.signal};
    calls.push(call);
    const overridden=fetchHook?await fetchHook(call,defaultResponse):undefined;
    const data=overridden===undefined?defaultResponse(call):overridden;
    return {ok:!data.__http,status:data.__http??200,json:async()=>data};
  };
  const client=new PairingClient({getDisplay:()=>display,onCommand:async command=>{handled.push(command);return onCommand?.(command);},
    onStatus:state=>{statuses.push(clone(state));return onStatus?.(state);},getToken:()=>TOKEN,storage:store,fetchImpl,
    setTimeoutImpl,clearTimeoutImpl,cryptoImpl:{getRandomValues(bytes){bytes.fill(7);return bytes;}}});
  return {client,calls,handled,statuses,pending,values,store,commands,
    setDisplay(value){display=value;},get display(){return display;},
    async tick(){const [id,timer]=pending.entries().next().value??[];if(!timer)return false;pending.delete(id);await timer.fn();return true;},
    get delay(){return pending.values().next().value?.delay;},
    queue(command='select',extra={}){commands.push({commandId:`command-${commands.length+calls.length}`,command,...extra});},
    setServerVersion(value){serverVersion=value;},
    by(path){return calls.filter(call=>call.path===path);}
  };
}

test('construction and refresh hints do not create credentials, connect, or start a timer',()=>{
  const f=fixture();assert.equal(f.client.active,false);assert.equal(f.client.publishSoon(),false);
  assert.equal(f.calls.length,0);assert.equal(f.values.size,0);assert.equal(f.pending.size,0);
  assert.deepEqual(f.client.state,{active:false,phase:'idle',connection:'offline',version:0});
});

test('explicit start publishes only current display and keeps the owner credential in protected headers',async()=>{
  const hidden='private-captured-context',f=fixture({display:{kind:'menu',label:'Next steps',copy:'1 of 2',
    selectedIndex:0,page:0,total:2,choices:[{label:'Sketch controls',description:'Jordan',disabled:false,
      step:{evidence:hidden,memoryId:'secret-memory'}}],memories:[hidden],clips:[hidden],ownerCredential:hidden,token:hidden}});
  const state=await f.client.start();assert.equal(state.phase,'waiting');assert.equal(f.calls.length,1);
  const call=f.calls[0];assert.equal(call.path,'/api/pair/owner');assert.equal(call.headers['X-Aster-Token'],TOKEN);
  assert.match(call.headers['X-Aster-Owner'],/^[a-f0-9]{64}$/);
  assert.deepEqual(call.body.display.choices,[{label:'Sketch controls',description:'Jordan',disabled:false}]);
  assert.doesNotMatch(JSON.stringify(call.body),/private-captured-context|secret-memory|memories|clips|ownerCredential|token/);
  assert.doesNotMatch(JSON.stringify(f.statuses),new RegExp(TOKEN+'|'+call.headers['X-Aster-Owner']));
  assert.equal(f.pending.size,1);assert.equal(f.delay,100);
  await f.client.start();assert.equal(f.calls.length,1,'Repeated start must not register twice.');
});

test('owner credential is stable across explicit restarts and clients sharing browser storage',async()=>{
  const f=fixture();await f.client.start();const owner=f.calls[0].headers['X-Aster-Owner'];f.client.stop();
  await f.client.start();assert.equal(f.calls[1].headers['X-Aster-Owner'],owner);f.client.stop();
  const second=fixture({storage:f.store});await second.client.start();assert.equal(second.calls[0].headers['X-Aster-Owner'],owner);
});

test('claim registers before using the supplied code and activates one serialized poll timer',async()=>{
  const f=fixture();await f.client.claim(' 123456 ');
  assert.deepEqual(f.calls.map(call=>call.path),['/api/pair/owner','/api/pair/claim']);
  assert.deepEqual(f.calls[1].body,{code:'123456'});assert.equal(f.client.state.connection,'connected');
  assert.equal(f.pending.size,1);await assert.rejects(f.client.claim(' '),/Enter the code/);
  assert.equal(f.calls.length,2);
});

test('claim preserves waiting status until the wearer approves instead of reporting a connected device',async()=>{
  const f=fixture({fetchHook:call=>call.path==='/api/pair/claim'?{version:1,connection:'waiting',status:'claimed'}:undefined});
  await f.client.claim('123456');
  assert.equal(f.client.state.connection,'waiting');assert.equal(f.client.state.phase,'waiting');assert.equal(f.pending.size,1);
});

test('assistant access is requested explicitly without copying the companion context',async()=>{
  const f=fixture();await f.client.claim('123456',{assistant:true});
  assert.deepEqual(f.calls.find(call=>call.path==='/api/pair/claim').body,{code:'123456',assistant:true});
  const invalid=fixture();await assert.rejects(invalid.client.claim('123456',{assistant:'yes'}),/valid glasses connection/);
  assert.equal(invalid.calls.length,0);
});

test('the selected display carries only a bounded attention hint and no private metadata',async()=>{
  for(const attention of ['ready','a'.repeat(17),{},42]){
    const privateText='private-attention-metadata',f=fixture({display:{kind:'reading',copy:'A completed answer',attention,
      attentionMetadata:{token:privateText},privateContext:privateText}});
    await f.client.start();const sent=f.calls[0].body.display;
    if(attention==='ready')assert.equal(sent.attention,'ready');else assert.equal(Object.hasOwn(sent,'attention'),false);
    assert.doesNotMatch(JSON.stringify(sent),/private-attention-metadata|attentionMetadata|privateContext|token/);
  }
});

test('unchanged heartbeat preserves display version and unchanged refresh does not create extra polls',async()=>{
  const f=fixture();await f.client.start();assert.equal(f.client.publishSoon(),false);assert.equal(f.delay,100);
  await f.tick();await f.tick();assert.deepEqual(f.by('/api/pair/publish').map(call=>call.body.version),[1,1]);
  assert.equal(f.client.state.version,1);assert.equal(f.pending.size,1);
  assert.deepEqual(f.calls.map(call=>call.path),['/api/pair/owner','/api/pair/publish','/api/pair/commands?wait=1','/api/pair/publish','/api/pair/commands?wait=1']);
});

test('changed refresh schedules a prompt publication without starting a second loop',async()=>{
  const f=fixture();await f.client.start();f.setDisplay({...f.display,copy:'A different selected card'});
  assert.equal(f.client.publishSoon(),true);assert.equal(f.delay,0);f.client.publishSoon();assert.equal(f.pending.size,1);
  await f.tick();assert.equal(f.client.state.version,2);assert.equal(f.by('/api/pair/publish')[0].body.display.copy,'A different selected card');
  assert.equal(f.client.publishSoon(),false);assert.equal(f.pending.size,1);
});

test('a current command executes once then acknowledges the resulting display before another publication',async()=>{
  let f;f=fixture({onCommand:command=>{assert.equal(command,'down');f.setDisplay({...f.display,copy:'Next card'});}});
  await f.client.start();f.queue('down');await f.tick();assert.deepEqual(f.handled,['down']);
  const ack=f.by('/api/pair/ack')[0];assert.deepEqual(ack.body,{commandId:ack.body.commandId,display:{...f.display},result:'applied',version:1});
  assert.equal(f.client.state.version,2);assert.equal(f.pending.size,1);
  assert.deepEqual(f.calls.slice(1).map(call=>call.path),['/api/pair/publish','/api/pair/commands?wait=1','/api/pair/ack']);
});

test('commands for an older published version are acknowledged stale without invoking navigation',async()=>{
  const f=fixture();await f.client.start();f.queue('select',{expectedVersion:0});await f.tick();
  assert.equal(f.handled.length,0);assert.equal(f.by('/api/pair/ack')[0].body.result,'stale');
});

test('a display changed while publication awaits makes the queued command stale',async()=>{
  const gate=deferred();let delayed=false;
  const f=fixture({fetchHook:async call=>{if(call.path==='/api/pair/publish'&&!delayed){delayed=true;await gate.promise;}}});
  await f.client.start();f.queue('select');const poll=f.tick();await flush();
  f.setDisplay({...f.display,copy:'Companion moved to another card'});assert.equal(f.client.publishSoon(),true);
  assert.equal(f.pending.size,0,'An in-flight poll must own the loop.');gate.resolve();await poll;
  assert.equal(f.handled.length,0);assert.equal(f.by('/api/pair/ack')[0].body.result,'stale');
  assert.equal(f.by('/api/pair/ack')[0].body.display.copy,'Companion moved to another card');
});

test('awaiting a command blocks competing publication and acknowledges its final snapshot',async()=>{
  const gate=deferred();let f;
  f=fixture({onCommand:async()=>{f.setDisplay({...f.display,copy:'Saving'});f.client.publishSoon();await gate.promise;
    f.setDisplay({...f.display,copy:'Saved'});f.client.publishSoon();}});
  await f.client.start();f.queue();const poll=f.tick();await flush();
  assert.equal(f.handled.length,1);assert.equal(f.by('/api/pair/publish').length,1);assert.equal(f.by('/api/pair/ack').length,0);
  assert.equal(f.pending.size,0);assert.equal(await f.tick(),false);await f.client.start();
  gate.resolve();await poll;assert.equal(f.by('/api/pair/ack')[0].body.display.copy,'Saved');
  assert.equal(f.by('/api/pair/publish').length,1);assert.equal(f.pending.size,1);assert.equal(f.delay,100);
});

test('a failed acknowledgement is not retried and a redelivered ID cannot repeat the action',async()=>{
  let f;
  f=fixture({onCommand:()=>{f.setDisplay({...f.display,copy:'Changed once'});},fetchHook:call=>{
    if(call.path==='/api/pair/ack')throw new Error(`Do not expose ${TOKEN} or ${call.headers['X-Aster-Owner']}`);
  }});
  await f.client.start();f.queue('select',{commandId:'same-id'});await f.tick();
  assert.equal(f.handled.length,1);assert.equal(f.delay,1000);assert.equal(f.client.state.connection,'offline');
  assert.doesNotMatch(JSON.stringify(f.statuses),new RegExp(TOKEN+'|'+f.calls[0].headers['X-Aster-Owner']));
  f.queue('select',{commandId:'same-id'});await f.tick();assert.equal(f.handled.length,1);assert.equal(f.by('/api/pair/ack').length,1);
});

test('failed, blocked, and unsupported commands cannot silently claim a successful application',async()=>{
  for(const [command,outcome,result] of [['select',false,'stale'],['up','failed','failed'],['quiet',undefined,'failed']]){
    const f=fixture({onCommand:()=>outcome});await f.client.start();f.queue(command);await f.tick();
    assert.equal(f.by('/api/pair/ack')[0].body.result,result);assert.equal(f.handled.length,command==='quiet'?0:1);
  }
  const f=fixture({onCommand:()=>{throw new Error('Handler failed');}});await f.client.start();f.queue();await f.tick();
  assert.equal(f.by('/api/pair/ack')[0].body.result,'failed');
});

test('stop during an outstanding command poll ignores late commands and clears the timer',async()=>{
  const gate=deferred(),f=fixture({fetchHook:async call=>{if(call.path==='/api/pair/commands?wait=1')await gate.promise;}});
  await f.client.start();f.queue();const poll=f.tick();await flush();f.client.stop();
  assert.equal(f.client.active,false);assert.equal(f.client.state.phase,'idle');gate.resolve();await poll;
  assert.equal(f.handled.length,0);assert.equal(f.by('/api/pair/ack').length,0);assert.equal(f.pending.size,0);
  assert.equal(f.client.publishSoon(),false);
});

test('stop during an awaited handler permits no late acknowledgement or loop resurrection',async()=>{
  const gate=deferred(),f=fixture({onCommand:async()=>{await gate.promise;}});
  await f.client.start();f.queue();const poll=f.tick();await flush();assert.equal(f.handled.length,1);
  f.client.stop();gate.resolve();await poll;assert.equal(f.by('/api/pair/ack').length,0);
  assert.equal(f.pending.size,0);assert.equal(f.client.state.phase,'idle');
});

test('a stopped generation cannot overwrite or dispatch into a newly started connection',async()=>{
  const gate=deferred();let delayed=false;
  const f=fixture({fetchHook:async call=>{if(call.path==='/api/pair/commands?wait=1'&&!delayed){delayed=true;await gate.promise;}}});
  await f.client.start();f.queue('select',{commandId:'old-command'});const oldPoll=f.tick();await flush();f.client.stop();
  await f.client.start();assert.equal(f.client.state.phase,'waiting');gate.resolve();await oldPoll;
  assert.equal(f.handled.length,0);assert.equal(f.by('/api/pair/ack').length,0);assert.equal(f.pending.size,1);
  f.queue('down',{commandId:'new-command'});await f.tick();assert.deepEqual(f.handled,['down']);
});

test('revocation stops polling and explicitly sends only the protected revoke request',async()=>{
  const f=fixture();assert.equal(await f.client.revoke(),false);assert.equal(f.calls.length,0);
  await f.client.start();assert.equal(await f.client.revoke(),true);assert.equal(f.pending.size,0);
  assert.equal(f.client.active,false);const revoke=f.by('/api/pair/revoke')[0];assert.deepEqual(revoke.body,{});
  assert.equal(revoke.headers['X-Aster-Owner'],f.calls[0].headers['X-Aster-Owner']);assert.equal(revoke.headers['X-Aster-Token'],TOKEN);
});

test('network interruption uses bounded backoff, reports no response credentials, and does not implicitly restart',async()=>{
  const f=fixture({fetchHook:call=>{if(call.path==='/api/pair/publish')throw new Error(`Secret ${TOKEN}`);}});
  await f.client.start();await f.tick();assert.equal(f.delay,1000);assert.equal(f.client.state.connection,'offline');
  assert.doesNotMatch(JSON.stringify(f.statuses),new RegExp(TOKEN));assert.equal(f.by('/api/pair/owner').length,1);
  f.client.stop();assert.equal(f.pending.size,0);
  const failed=fixture({fetchHook:()=>{throw new Error(`Secret ${TOKEN}`);}});
  await assert.rejects(failed.client.start(),error=>/unavailable/.test(error.message)&&!error.message.includes(TOKEN));
  assert.equal(failed.client.active,false);assert.equal(failed.pending.size,0);
});

test('unavailable persistent owner storage fails closed before any network operation',async()=>{
  const f=fixture({storage:{getItem(){throw new Error('Storage denied');},setItem(){}}});
  await assert.rejects(f.client.start(),/unavailable/);assert.equal(f.calls.length,0);
  assert.equal(f.client.active,false);assert.equal(f.pending.size,0);
});

test('late registration and claim errors are ignored after an intentional stop',async()=>{
  for(const path of ['/api/pair/owner','/api/pair/claim']){
    const gate=deferred(),f=fixture({fetchHook:async call=>{if(call.path===path){await gate.promise;throw new Error('Late network error');}}});
    const operation=path==='/api/pair/owner'?f.client.start():f.client.claim('123456');
    await flush();assert.ok(f.by(path).length);f.client.stop();const statusCount=f.statuses.length;
    gate.resolve();await operation;assert.equal(f.client.state.phase,'idle');assert.equal(f.pending.size,0);
    assert.equal(f.statuses.length,statusCount,'Stopped work must not show a late connection error.');
  }
});

test('an expired display version re-registers the current screen and clears the recovered connection error',async()=>{
  let publications=0,f;
  f=fixture({fetchHook:call=>{
    if(call.path==='/api/pair/publish'){
      publications++;
      if(publications===1)throw new Error('Temporary network loss');
      if(publications===2){f.setServerVersion(7);return {__http:409,code:'stale_display',error:`Secret ${TOKEN}`};}
    }
  }});
  await f.client.start();await f.tick();assert.ok(f.client.state.error);assert.equal(f.delay,1000);
  f.setDisplay({...f.display,copy:'Present screen after expiry'});await f.tick();
  assert.equal(f.by('/api/pair/owner').length,2);assert.equal(f.by('/api/pair/owner')[1].body.display.copy,'Present screen after expiry');
  assert.equal(f.client.state.version,7);assert.equal(Object.hasOwn(f.client.state,'error'),false);
  await f.tick();assert.equal(f.client.state.connection,'connected');assert.equal(Object.hasOwn(f.client.state,'error'),false);
  assert.deepEqual(f.by('/api/pair/publish').map(call=>call.body.version),[1,1,7]);
  assert.doesNotMatch(JSON.stringify(f.statuses),new RegExp(TOKEN));assert.equal(f.handled.length,0);
});

test('a conflicting acknowledgement resynchronises without re-executing or retrying that delivered command',async()=>{
  let f;
  f=fixture({onCommand:()=>{f.setDisplay({...f.display,copy:'Applied once before expiry'});},fetchHook:call=>{
    if(call.path==='/api/pair/ack'){f.setServerVersion(8);return {__http:409,code:'stale_display'};}
  }});
  await f.client.start();f.queue('select',{commandId:'expired-command'});await f.tick();
  assert.deepEqual(f.handled,['select']);assert.equal(f.by('/api/pair/ack').length,1);
  assert.equal(f.by('/api/pair/owner').length,2);assert.equal(f.client.state.version,8);
  assert.equal(f.by('/api/pair/owner')[1].body.display.copy,'Applied once before expiry');
  f.queue('select',{commandId:'expired-command'});await f.tick();
  assert.deepEqual(f.handled,['select']);assert.equal(f.by('/api/pair/ack').length,1);
});

test('authentication failure stops the loop and requests a companion refresh without leaking server errors',async()=>{
  const f=fixture({fetchHook:call=>call.path==='/api/pair/publish'?{__http:403,error:`Sensitive ${TOKEN}`} :undefined});
  await f.client.start();await f.tick();assert.equal(f.client.active,false);assert.equal(f.pending.size,0);
  assert.match(f.client.state.error,/Refresh the companion page/);assert.doesNotMatch(JSON.stringify(f.statuses),new RegExp(TOKEN));
  assert.equal(f.client.publishSoon(),false);assert.equal(await f.tick(),false);
  assert.equal(f.by('/api/pair/owner').length,1,'A permission failure must not attempt automatic registration.');
  const claim=fixture({fetchHook:call=>call.path==='/api/pair/claim'?{__http:403,error:`Sensitive ${TOKEN}`} :undefined});
  await assert.rejects(claim.client.claim('123456'),/Refresh the companion page/);
  assert.equal(claim.client.active,false);assert.equal(claim.client.state.active,false);
  assert.equal(claim.pending.size,0);assert.equal(claim.client.state.phase,'offline');
});

test('unrelated version conflicts do not re-register automatically',async()=>{
  const f=fixture({fetchHook:call=>call.path==='/api/pair/publish'?{__http:409,code:'other_conflict'}:undefined});
  await f.client.start();await f.tick();assert.equal(f.by('/api/pair/owner').length,1);
  assert.equal(f.delay,1000);assert.equal(f.client.state.connection,'offline');
});

test('a late resynchronisation cannot restart polling after the connection is stopped',async()=>{
  const gate=deferred();let owners=0;
  const f=fixture({fetchHook:async call=>{
    if(call.path==='/api/pair/publish')return {__http:409,code:'stale_display'};
    if(call.path==='/api/pair/owner'&&++owners>1)await gate.promise;
  }});
  await f.client.start();const poll=f.tick();await flush();assert.equal(f.by('/api/pair/owner').length,2);
  f.client.stop();gate.resolve();await poll;assert.equal(f.pending.size,0);
  assert.equal(f.client.state.phase,'idle');assert.equal(f.by('/api/pair/commands?wait=1').length,0);
});

test('nested server conflict errors recover the display version without trusting their message text',async()=>{
  let conflict=true,f;
  f=fixture({fetchHook:call=>{
    if(call.path==='/api/pair/publish'&&conflict){conflict=false;f.setServerVersion(9);
      return {__http:409,error:{code:'stale_display',message:`Private ${TOKEN}`}};}
  }});
  await f.client.start();await f.tick();assert.equal(f.by('/api/pair/owner').length,2);
  assert.equal(f.client.state.version,9);assert.equal(Object.hasOwn(f.client.state,'error'),false);
  assert.doesNotMatch(JSON.stringify(f.statuses),new RegExp(TOKEN));
});

test('claim failures use only allowlisted useful messages, including the actual nested server format',async()=>{
  for(const [code,expected] of [['invalid_code',/six-digit/],['code_unavailable',/expired or was already used/],
    ['code_not_found',/not found/],['pairing_expired',/expired/],['already_claimed',/already used/],
    ['too_many_attempts',/Wait a minute/],['device_limit',/Disconnect/],['toString',/unavailable/]]){
    const f=fixture({fetchHook:call=>call.path==='/api/pair/claim'?{__http:404,error:{code,message:`Private ${TOKEN}`}}:undefined});
    await assert.rejects(f.client.claim('123456'),expected);assert.match(f.client.state.error,expected);
    assert.doesNotMatch(JSON.stringify(f.statuses),new RegExp(TOKEN));f.client.stop();
  }
});

test('default native fetch and timer wrappers preserve the Window receiver',async()=>{
  const originals={fetch:globalThis.fetch,setTimeout:globalThis.setTimeout,clearTimeout:globalThis.clearTimeout};
  const pending=new Map(),calls=[];let id=0,client;
  try{
    globalThis.fetch=async function(path){
      assert.equal(this,globalThis,'Native fetch requires its Window receiver.');calls.push(path);
      return {ok:true,status:200,json:async()=>path.startsWith('/api/pair/commands')?{commands:[]}:{version:1,connection:'waiting'}};
    };
    globalThis.setTimeout=function(fn,delay){assert.equal(this,globalThis,'Native timer requires its Window receiver.');
      const timer=++id;pending.set(timer,{fn,delay});return timer;};
    globalThis.clearTimeout=function(timer){assert.equal(this,globalThis,'Native clearTimeout requires its Window receiver.');pending.delete(timer);};
    const values=new Map();client=new PairingClient({getDisplay:()=>({copy:'Current selected card'}),onCommand:()=>{},getToken:()=>TOKEN,
      storage:{getItem:key=>values.get(key)??null,setItem:(key,value)=>values.set(key,value)},
      cryptoImpl:{getRandomValues(bytes){bytes.fill(3);return bytes;}}});
    await client.start();const [timer,entry]=pending.entries().next().value;pending.delete(timer);await entry.fn();
    assert.deepEqual(calls,['/api/pair/owner','/api/pair/publish','/api/pair/commands?wait=1']);
    client.stop();assert.equal(pending.size,0);
  }finally{
    client?.stop();globalThis.fetch=originals.fetch;globalThis.setTimeout=originals.setTimeout;globalThis.clearTimeout=originals.clearTimeout;
  }
});

test('display projection retains only the explicit panel, details, and undo UI contract',async()=>{
  const f=fixture({display:{kind:'reading',copy:'Saved action',panelOpen:true,panelId:'step-details',detailsAvailable:true,
    detailsLabel:'Details',undoAvailable:true,undoLabel:'Undo complete',undoSnapshot:{private:'PRIVATE'},
    panelState:{token:'PRIVATE'}}});
  await f.client.start();assert.deepEqual(f.calls[0].body.display,{kind:'reading',copy:'Saved action',panelId:'step-details',
    detailsLabel:'Details',undoLabel:'Undo complete',panelOpen:true,detailsAvailable:true,undoAvailable:true});
  assert.doesNotMatch(JSON.stringify(f.calls[0].body),/PRIVATE|undoSnapshot|panelState/);
});

test('details and undo commands share the same version and once-only delivery guards',async()=>{
  let f;f=fixture({onCommand:command=>{f.setDisplay({...f.display,copy:command==='details'?'Original quote':'Restored exact action'});}});
  await f.client.start();f.queue('details',{commandId:'details-command'});await f.tick();
  f.queue('undo',{commandId:'undo-command'});await f.tick();
  assert.deepEqual(f.handled,['details','undo']);assert.deepEqual(f.by('/api/pair/ack').map(call=>call.body.result),['applied','applied']);
  f.queue('undo',{commandId:'undo-command'});await f.tick();assert.deepEqual(f.handled,['details','undo']);
  f.queue('undo',{commandId:'old-undo',expectedVersion:1});await f.tick();assert.equal(f.by('/api/pair/ack').at(-1).body.result,'stale');
});
