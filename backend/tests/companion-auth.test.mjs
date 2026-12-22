import test from 'node:test';
import assert from 'node:assert/strict';
import {webcrypto} from 'node:crypto';
import {CompanionAccess,hostedStreamEndpoint} from '../companion-auth.js';

const token='a'.repeat(48),newToken='b'.repeat(48),owner='c'.repeat(64);
function store(initial={}){const map=new Map(Object.entries(initial));return {map,getItem:key=>map.get(key)||null,setItem:(key,value)=>map.set(key,value),removeItem:key=>map.delete(key)};}
const response=(status,data)=>({status,ok:status>=200&&status<300,json:async()=>data});
function deferred(){let resolve;const promise=new Promise(yes=>resolve=yes);return {resolve,promise};}
function fixture(fetchImpl){const local=store(),session=store(),requests=[];let expired=0;const client=new CompanionAccess({localStorage:local,sessionStorage:session,cryptoImpl:webcrypto,onExpired:()=>expired++,fetchImpl:async(path,options)=>{requests.push({path,options});return fetchImpl(path,options);}});return {client,local,session,requests,expired:()=>expired};}

test('construction makes no requests or persistent writes before explicit use',()=>{
  const f=fixture(()=>{throw new Error('Unexpected request');});
  assert.equal(f.client.token,null);assert.equal(f.requests.length,0);assert.equal(f.local.map.size,0);assert.equal(f.session.map.size,0);
});
test('unlock sends the code once and stores only a tab session and a stable workspace capability',async()=>{
  const f=fixture(()=>response(200,{token,expiresIn:604800}));
  await f.client.unlock(' private-code ');
  const request=f.requests[0];assert.equal(request.path,'/api/auth/session');assert.equal(request.options.method,'POST');assert.equal(request.options.cache,'no-store');
  const body=JSON.parse(request.options.body);assert.equal(body.code,'private-code');assert.match(body.owner,/^[a-f0-9]{64}$/);
  assert.deepEqual([...f.session.map],[['aster.companion-session.v1',token]]);
  assert.deepEqual([...f.local.map],[['aster.pairing-owner.v1',body.owner]]);
  assert.ok(!JSON.stringify([...f.local.map,...f.session.map]).includes('private-code'));
  await f.client.request('/api/ask',{method:'POST',headers:{'Content-Type':'application/json'}});
  assert.equal(f.requests[1].options.headers['X-Aster-Token'],token);assert.equal(f.requests[1].options.headers['X-Aster-Owner'],body.owner);
});
test('cached session uses the existing pairing owner without replacing it',async()=>{
  const session=store({'aster.companion-session.v1':token}),local=store({'aster.pairing-owner.v1':owner}),requests=[];
  const client=new CompanionAccess({sessionStorage:session,localStorage:local,fetchImpl:async(path,options)=>{requests.push(options);return response(200,{});}});
  await client.request('/api/status');assert.equal(client.token,token);assert.deepEqual(requests[0].headers,{'X-Aster-Token':token,'X-Aster-Owner':owner});
});
test('invalid saved credentials are never sent; malformed unlock replies are not saved',async()=>{
  const session=store({'aster.companion-session.v1':'<unsafe>'}),local=store({'aster.pairing-owner.v1':owner}),requests=[];
  const client=new CompanionAccess({sessionStorage:session,localStorage:local,fetchImpl:async(path,options)=>{requests.push(options);return response(200,{token:'unsafe token'});}});
  await client.request('/api/status');assert.deepEqual(requests[0].headers,{});assert.equal(client.token,null);
  await assert.rejects(client.unlock('code'),/invalid session/);assert.equal(client.token,null);
});
test('denied access shows bounded messages and never saves response text or credentials',async()=>{
  for(const status of [401,429,500]){
    const f=fixture(()=>response(status,{error:{message:'private server detail and code'}}));
    await assert.rejects(f.client.unlock('secret-value'),error=>!error.message.includes('private server detail')&&!error.message.includes('secret-value'));
    assert.equal(f.client.token,null);assert.equal(f.session.map.size,0);
  }
});
test('an expired authorized request clears only the session and does not retry the operation',async()=>{
  let calls=0;const f=fixture(()=>response(++calls===1?200:401,{token}));
  f.local.setItem('retained-note','user-note');f.session.setItem('retained-view','reading');
  await f.client.unlock('code');const expired=await f.client.request('/api/ask',{method:'POST',body:'{"question":"first"}'});
  assert.equal(expired.status,401);assert.equal(calls,2);assert.equal(f.expired(),1);assert.equal(f.client.token,null);assert.equal(f.local.getItem('retained-note'),'user-note');assert.equal(f.session.getItem('retained-view'),'reading');assert.match(f.local.getItem('aster.pairing-owner.v1'),/^[a-f0-9]{64}$/);
});
test('a late 401 from an older session cannot erase a newer unlock',async()=>{
  const old=deferred();let unlocks=0;
  const f=fixture(path=>path==='/api/auth/session'?response(200,{token:++unlocks===1?token:newToken}):old.promise);
  await f.client.unlock('first');const request=f.client.request('/api/ask',{method:'POST'});
  await f.client.unlock('second');old.resolve(response(401,{}));await request;
  assert.equal(f.client.token,newToken);assert.equal(f.session.getItem('aster.companion-session.v1'),newToken);assert.equal(f.expired(),0);
});
test('lock during an awaited unlock prevents its late response from restoring access',async()=>{
  const pending=deferred(),f=fixture(()=>pending.promise);
  const unlock=f.client.unlock('code');f.client.clear();pending.resolve(response(200,{token}));
  await assert.rejects(unlock,/cancelled/);assert.equal(f.client.token,null);assert.equal(f.session.map.size,0);
});
test('a newer unlock wins regardless of response order',async()=>{
  const first=deferred(),second=deferred();let calls=0;
  const f=fixture(()=>++calls===1?first.promise:second.promise);
  const earlier=f.client.unlock('first'),latest=f.client.unlock('second');second.resolve(response(200,{token:newToken}));await latest;
  first.resolve(response(200,{token}));await assert.rejects(earlier,/cancelled/);assert.equal(f.client.token,newToken);
});
test('blocked tab storage uses an in-memory session without a persistent fallback',async()=>{
  const local=store({'aster.pairing-owner.v1':owner}),session={getItem(){throw new Error();},setItem(){throw new Error();},removeItem(){throw new Error();}};
  const client=new CompanionAccess({localStorage:local,sessionStorage:session,fetchImpl:async()=>response(200,{token})});
  await client.unlock('private-code');assert.equal(client.token,token);assert.deepEqual([...local.map],[['aster.pairing-owner.v1',owner]]);client.clear();assert.equal(client.token,null);
});

test('the hosted stream setting accepts only the exact Aster project endpoint',()=>{
  const endpoint='https://aster-api-000000000000.europe-west2.run.app/api/ask/stream';
  assert.equal(hostedStreamEndpoint(endpoint),endpoint);
  for(const value of [null,undefined,{},'https://example.com/api/ask/stream',
    endpoint+'?token=value',endpoint+'#fragment',endpoint+'/',endpoint.replace('https:','http:'),
    endpoint.replace('https://','https://name:password@'),endpoint.replace('.run.app','.run.app.evil.test'),
    endpoint.replace('aster-api-','different-api-'),endpoint.replace('.app/','.app:443/'),
    endpoint.replace('.app/','.app./'),endpoint.replace('/api/','/%61pi/'),' '+endpoint,
    endpoint.replace('/api/ask/stream','/api/auth/session')])assert.equal(hostedStreamEndpoint(value),null,String(value));
});
