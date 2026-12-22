import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import vm from 'node:vm';
import * as glassesCore from '../glasses-core.js';
import {capability, commandOutcome, commandPayload, deviceStateUpdate, escapeHTML, glassesCardHTML, nearbyChoices, pairingCode, projectDisplay, splitReadingText, wearerReadingPages} from '../glasses-core.js';

const id = 'dbfda651-ae33-442c-9ea0-c748077082f0';
const display = {kind:'reading',label:'Next step',copy:'Ask Jo by Friday.',detail:'Owner: Jo\nDue: Friday',source:'Original meeting',page:0,total:2,selectLabel:'Actions',previousDisabled:true,nextDisabled:false};

test('display projection keeps literal reviewed metadata and strips companion data', () => {
  const projected = projectDisplay({...display, ownerToken:'secret', providerKey:'key', storage:[{secret:true}]});
  assert.equal(projected.copy, display.copy);
  assert.equal(projected.detail, display.detail);
  assert.equal(projected.source, display.source);
  assert.equal(projected.ownerToken, undefined);
  assert.equal(projected.providerKey, undefined);
  assert.equal(projected.storage, undefined);
  assert.ok(Object.isFrozen(projected));
});

test('only three nearby choices appear, including the selected boundary choice', () => {
  const choices = Array.from({length:8}, (_, index) => ({id:`item-${index}`,label:`Step ${index}`}));
  for (const selectedIndex of [0,1,4,7]) {
    const projected = projectDisplay({...display, choices, selectedIndex});
    const nearby = nearbyChoices(projected);
    assert.equal(nearby.length, 3);
    assert.equal(nearby.filter(choice => choice.selected).length, 1);
    assert.equal(nearby.find(choice => choice.selected).label, `Step ${selectedIndex}`);
  }
});

test('invalid choices cannot shift the selected reviewed choice', () => {
  const projected = projectDisplay({choices:[null,{label:'First'},{label:5},{label:'Selected',disabled:true}],selectedIndex:3});
  assert.deepEqual(projected.choices.map(choice => choice.label), ['First','Selected']);
  assert.equal(projected.selectedIndex, 1);
  assert.equal(projected.selectDisabled, true);
});

test('selected indexes and reading positions stay in bounds', () => {
  const projected = projectDisplay({choices:[{label:'Only'}],selectedIndex:99,page:-4,total:0});
  assert.equal(projected.selectedIndex, 0);
  assert.equal(projected.page, 0);
  assert.equal(projected.total, 1);
  assert.equal(projectDisplay({...display,page:99}).page, 1);
  assert.equal(projectDisplay(null), null);
  assert.equal(projectDisplay([]), null);
});

test('display markup escapes all dynamic fields and does not create action handlers', () => {
  const attack = '<img src=x onerror="steal()"> & \'quoted\'';
  const html = glassesCardHTML(projectDisplay({label:attack,title:attack,copy:attack,detail:attack,source:attack,choices:[{label:attack,description:attack}]}));
  assert.ok(html.includes('&lt;img'));
  assert.ok(!html.includes('<img'));
  assert.ok(!html.includes('onclick='));
  assert.ok(!html.includes('<button'));
  assert.equal(escapeHTML('<>&"\''), '&lt;&gt;&amp;&quot;&#39;');
});

test('older polling responses cannot replace newer cards or acknowledge an old action', () => {
  const previous = deviceStateUpdate({status:'connected',version:8,display}).state;
  const update = deviceStateUpdate({status:'connected',version:7,display:{copy:'Stale'},commandStatus:{commandId:id,status:'complete'}},previous);
  assert.equal(update.state, previous);
  assert.equal(update.stale, true);
  assert.equal(update.changed, false);
});

test('same-version heartbeat preserves display identity while updating presence and acknowledgment', () => {
  const previous = deviceStateUpdate({status:'connected',version:8,display}).state;
  const status = {commandId:id,status:'complete'};
  const update = deviceStateUpdate({status:'offline',version:8,display:{copy:'Unexpected replacement'},commandStatus:status},previous);
  assert.equal(update.state.display, previous.display);
  assert.equal(update.state.status, 'offline');
  assert.equal(commandOutcome(update.state.commandStatus,id), 'complete');
  assert.equal(update.changed, true);
});

test('new versions update the card and malformed state is rejected', () => {
  const previous = deviceStateUpdate({status:'connected',version:8,display}).state;
  const update = deviceStateUpdate({status:'connected',version:9,display:{...display,copy:'New reviewed step'}},previous);
  assert.equal(update.state.display.copy, 'New reviewed step');
  for (const bad of [{status:'paired',version:9},{status:'connected',version:-1},{status:'connected',version:'9'},{status:'connected',version:NaN},null]) assert.equal(deviceStateUpdate(bad,previous), null);
});

test('command payload is exactly scoped to a supported command, integer version and UUID', () => {
  assert.deepEqual(commandPayload('select',8,id), {command:'select',version:8,commandId:id});
  for (const [command,version,commandId] of [['delete',8,id],['select',-1,id],['select','8',id],['select',8,'not-a-uuid'],['back',1.5,id]]) assert.equal(commandPayload(command,version,commandId), null);
});

test('command acknowledgment belongs to exactly one submitted action', () => {
  assert.equal(commandOutcome({commandId:id,status:'pending'},id),'pending');
  assert.equal(commandOutcome({commandId:id,status:'queued'},id),'pending');
  assert.equal(commandOutcome({commandId:id,status:'complete'},id),'complete');
  assert.equal(commandOutcome({id,status:'rejected'},id),'rejected');
  assert.equal(commandOutcome({commandId:'another',status:'complete'},id),null);
  assert.equal(commandOutcome({commandId:id,status:'mystery'},id),null);
});

test('pairing codes keep leading zeroes and capabilities exclude URL syntax', () => {
  assert.equal(pairingCode('012345'),'012345');
  for (const code of [123456,'12345','1234567','12 345','<code>']) assert.equal(pairingCode(code),null);
  assert.equal(capability('a'.repeat(32)),'a'.repeat(32));
  for (const token of ['short','https://secret.example/token','a'.repeat(300),'a'.repeat(24)+'?owner=key']) assert.equal(capability(token),null);
});

test('local overflow keeps every character, words where possible and complete Unicode symbols', () => {
  const copy = ('Owner Jo\r\nDue Friday\nThis is a literal meeting quote 🌱. ').repeat(12);
  const parts = splitReadingText(copy);
  assert.ok(parts.length > 1);
  assert.equal(parts.join(''), copy);
  assert.ok(parts.every(part => part.length <= 170));
  assert.ok(parts.every(part => !/[\uD800-\uDBFF]$/.test(part) && !/^\uDC00/.test(part)));
  assert.ok(parts.every((part,index) => index === parts.length - 1 || !part.endsWith('\r')));
});

test('short multiline copy, title, detail and source split without dropping final facts', () => {
  const multiline = 'Line\n'.repeat(20);
  const parts = splitReadingText(multiline);
  assert.ok(multiline.length < 170);
  assert.ok(parts.length > 1);
  assert.equal(parts.join(''),multiline);
  assert.ok(parts.every(part => part.split(/\r\n|\r|\n/).length <= 5));
  for (const field of ['copy','title','detail','source']) {
    const projected = projectDisplay({copy:'',title:'',detail:'',source:'',[field]:multiline});
    const pages = wearerReadingPages(projected);
    const text = field === 'detail' ? pages.filter(page => page.label === 'Details').map(page => page.copy).join('') :
      field === 'source' ? pages.filter(page => page.label === 'Source').map(page => page.copy).join('') : pages.map(page => page.copy).join('');
    assert.equal(text,multiline,field);
    assert.ok(pages.every(page => page.copy.split(/\r\n|\r|\n/).length <= 5),field);
  }
});

test('Unicode forced breaks preserve exact copy, title, detail and source within five lines', () => {
  const lineBreaks = /\r\n|[\r\n\u0085\u2028\u2029]/;
  for (const separator of ['\u0085','\u2028','\u2029']) {
    const literal = `Fact${separator}`.repeat(20);
    const parts = splitReadingText(literal);
    assert.ok(literal.length < 170);
    assert.ok(parts.length > 1);
    assert.equal(parts.join(''),literal);
    assert.ok(parts.every(part => part.split(lineBreaks).length <= 5));
    for (const field of ['copy','title','detail','source']) {
      const pages = wearerReadingPages(projectDisplay({copy:'',title:'',detail:'',source:'',[field]:literal}));
      const text = field === 'detail' ? pages.filter(page => page.label === 'Details').map(page => page.copy).join('') :
        field === 'source' ? pages.filter(page => page.label === 'Source').map(page => page.copy).join('') : pages.map(page => page.copy).join('');
      assert.equal(text,literal,`${field}: U+${separator.codePointAt(0).toString(16)}`);
      assert.ok(pages.every(page => page.copy.split(lineBreaks).length <= 5),field);
    }
  }
  const mixed = 'A\r\nB\u0085C\u2028D\u2029E\n'.repeat(8);
  const parts = splitReadingText(mixed);
  assert.equal(parts.join(''),mixed);
  assert.ok(parts.every(part => part.split(lineBreaks).length <= 5));
  assert.ok(parts.every(part => !part.endsWith('\r')));
});

test('compact reviewed owner and due remain together and long details receive local cards', () => {
  const compact = projectDisplay(display);
  assert.equal(wearerReadingPages(compact)[0], compact);
  const long = projectDisplay({...display,detail:('Owner Jo\nDue as discussed\n').repeat(20)});
  const pages = wearerReadingPages(long);
  assert.equal(pages[0].copy, display.copy);
  assert.equal(pages.filter(page => page.label === 'Details').map(page => page.copy).join(''), long.detail);
  assert.ok(pages.every(page => page.copy.length <= 170));
});

test('menus remain one remote state and are never locally resequenced', () => {
  const menu = projectDisplay({...display,choices:[{label:'Complete'},{label:'Back'}],selectedIndex:1});
  assert.deepEqual(wearerReadingPages(menu), [menu]);
  assert.equal(nearbyChoices(menu).find(choice => choice.selected).label, 'Back');
});

const clientSource = (await readFile(new URL('../glasses.js', import.meta.url), 'utf8')).replace(/^import .*;\n/gm, '');
const response = (body, status = 200) => ({ok:status >= 200 && status < 300, status, json:async () => body});
async function clientHarness(handler, initialToken = null, {sessionValues = [], historyState = null, audioContextClass, initialQuiet = false} = {}) {
  const elements = new Map(), timers = new Map(), documentEvents = new Map(), windowEvents = new Map();
  const saved = new Map(initialToken ? [['aster-device-v1',initialToken]] : []), calls = [];
  if (initialQuiet) saved.set('aster-quiet-v1','true');
  const sessionSaved = new Map(sessionValues);
  let timerId = 0, now = 1000, uuidCounter = 0;
  const historyEntries = historyState ? [null,historyState] : [null];
  let historyIndex = historyEntries.length - 1;
  const history = {
    get state() { return historyEntries[historyIndex]; },
    pushState(state) { historyEntries.splice(historyIndex + 1); historyEntries.push(state); historyIndex++; },
    back() { if (historyIndex > 0) { historyIndex--; windowEvents.get('popstate')?.({state:history.state}); } },
  };
  const document = {hidden:false, activeElement:null, body:{id:'body'},
    addEventListener(name, callback) { documentEvents.set(name,callback); },
    getElementById(id) { return elements.get(id); },
    querySelector(selector) { return selector === '.glass' ? elements.get('glass') : null; },
    querySelectorAll() { return ['previous','select','next','details','undo'].map(id => elements.get(id)); }};
  for (const id of ['glass','connection','quiet','pairing','paired','pair-heading','pair-code','pair-copy','approval','approve','reject','refresh-code','retry','quiet-view','card','notice','position','previous','select','next','details','undo']) {
    const classes = new Set();
    elements.set(id,{id, hidden:false, disabled:false, textContent:'', innerHTML:'', attributes:{}, listeners:{},
      dataset:{...({previous:{command:'up'},select:{command:'select'},next:{command:'down'},details:{command:'details'},undo:{command:'undo'}}[id] || {})},
      classList:{toggle(name,on) { if (on) classes.add(name); else classes.delete(name); },add(name) { classes.add(name); },remove(name) { classes.delete(name); },contains(name) { return classes.has(name); }},
      setAttribute(name,value) { this.attributes[name] = value; },
      addEventListener(name, callback) { this.listeners[name] = callback; },
      focus() { document.activeElement = this; }});
  }
  document.activeElement = document.body;
  const sandbox = {...glassesCore, document, AbortController,
    crypto:{randomUUID:() => `${id.slice(0,-12)}${(parseInt(id.slice(-12),16) + uuidCounter++).toString(16).padStart(12,'0')}`},
    Date:class extends Date { static now() { return now; } },
    localStorage:{getItem:key => saved.get(key) ?? null,setItem:(key,value) => saved.set(key,value),removeItem:key => saved.delete(key)},
    sessionStorage:{getItem:key => sessionSaved.get(key) ?? null,setItem:(key,value) => sessionSaved.set(key,value),removeItem:key => sessionSaved.delete(key)},
    initInputDebug:() => ({dispose(){}}),
    setTimeout(fn,delay) { const key = ++timerId; timers.set(key,{fn,delay}); return key; },
    clearTimeout(key) { timers.delete(key); },
    window:{history,AudioContext:audioContextClass,addEventListener(name, callback) { windowEvents.set(name,callback); }},
    fetch:async (path,options) => { calls.push({path,options}); return handler(path,options,calls); }};
  vm.runInNewContext(`${clientSource}\nglobalThis.inspect = () => ({token,pairing,state,pending,quiet,failures,stopped,localPage,deferredBack});`,sandbox);
  const flush = async () => { for (let index = 0; index < 8; index++) await new Promise(resolve => setImmediate(resolve)); };
  await flush();
  return {elements, calls, saved, sessionSaved, timers, document, documentEvents, windowEvents, history, historyEntries, historyIndex:() => historyIndex, inspect:sandbox.inspect, flush,
    advance(ms) { now += ms; },
    async runTimer() { const next = [...timers.entries()].sort((a,b) => a[1].delay - b[1].delay)[0]; assert.ok(next,'A retry/poll timer exists'); timers.delete(next[0]); next[1].fn(); await flush(); },
    async click(elementId) { elements.get(elementId).listeners.click({detail:0}); await flush(); }};
}

test('wearer issues a device pass only after explicit detail-zero approval', async () => {
  const token = 'd'.repeat(32), secret = 'p'.repeat(32);
  const client = await clientHarness((path) => path === '/api/pair/start' ? response({code:'012345',secret,expiresIn:120}) :
    path === '/api/pair/poll' ? response({status:'awaitingApproval',expiresIn:59}) : path === '/api/pair/approve' ? response({status:'paired',deviceToken:token}) : response({status:'connected',version:1,display}));
  assert.equal(client.elements.get('pair-code').textContent,'012345');
  assert.equal(client.calls[0].options.headers['X-Aster-Owner'],undefined);
  assert.equal(client.calls[0].options.body,'{}');
  await client.runTimer();
  assert.equal(JSON.parse(client.calls[1].options.body).secret,secret);
  assert.equal(client.saved.has('aster-device-v1'),false);
  assert.equal(client.elements.get('pair-heading').textContent,'Approve display access?');
  assert.equal(client.document.activeElement.id,'approve');
  await client.click('approve');
  assert.equal(client.saved.get('aster-device-v1'),token);
  assert.deepEqual(JSON.parse(client.calls[2].options.body),{secret,approved:true});
  await client.runTimer();
  assert.equal(client.elements.get('connection').textContent,'Connected to companion');
  assert.equal(client.calls[3].options.headers['X-Aster-Device'],token);
  assert.ok(client.calls.every(call => !call.path.includes(token) && !call.path.includes(secret)));
  assert.ok(!client.documentEvents.has('keydown'));
  assert.ok(client.windowEvents.has('popstate'));
});

test('an expired code renews automatically before any obsolete pairing poll', async () => {
  let starts = 0;
  const client = await clientHarness(path => {
    assert.equal(path,'/api/pair/start');
    starts++;
    return response({code:starts === 1 ? '012345' : '234567',secret:'p'.repeat(32),expiresIn:1});
  });
  client.advance(1001);
  await client.runTimer();
  assert.equal(starts,2);
  assert.equal(client.elements.get('pair-code').textContent,'234567');
});

test('one input stays pending until matching acknowledgment and refreshes immediately after acceptance', async () => {
  let accept, submitted = null;
  const token = 'd'.repeat(32);
  const client = await clientHarness((path,options) => {
    if (path === '/api/device/command') { submitted = JSON.parse(options.body); return new Promise(resolve => { accept = resolve; }); }
    const commandId = submitted?.commandId;
    return response({status:'connected',version:commandId ? 2 : 1,display:commandId ? {...display,copy:'The next reviewed card.'} : display,
      ...(commandId ? {commandStatus:{commandId,status:'complete'}} : {})});
  },token);
  await client.click('select');
  await client.click('select');
  assert.equal(client.calls.filter(call => call.path === '/api/device/command').length,1);
  assert.equal(client.inspect().pending.commandId,id);
  assert.equal(client.elements.get('select').attributes['aria-disabled'],'true');
  assert.equal(client.elements.get('select').hidden,true);
  assert.equal(client.document.activeElement.id,'quiet');
  await client.click('quiet');
  assert.equal(client.inspect().quiet,true);
  accept(response({commandId:id,status:'pending'}));
  await client.flush();
  assert.equal(client.inspect().pending,null);
  assert.equal(client.inspect().state.display.copy,'The next reviewed card.');
  assert.equal(client.calls.at(-1).path,'/api/device/state');
  assert.equal(client.inspect().quiet,true);
  await client.click('quiet');
  assert.equal(client.inspect().quiet,false);
  assert.ok(client.elements.get('card').innerHTML.includes('The next reviewed card.'));
});

test('a heartbeat leaves the native focused control and reading DOM unchanged', async () => {
  let requestCount = 0;
  const client = await clientHarness(() => response({status:'connected',version:8,display:++requestCount === 1 ? display : {...display,copy:'A same-version replacement'}}),'d'.repeat(32));
  const control = client.elements.get('select'), html = client.elements.get('card').innerHTML;
  control.focus();
  await client.runTimer();
  assert.ok(client.calls[1].path.includes('version=8&wait=8'));
  assert.equal(client.document.activeElement,control);
  assert.equal(client.elements.get('card').innerHTML,html);
});

test('a revoked device clears its capability and returns to a new pairing code', async () => {
  const client = await clientHarness(path => path.startsWith('/api/device/state') ? response({error:'revoked'},401) : response({code:'654321',secret:'p'.repeat(32),expiresIn:120}),'d'.repeat(32));
  assert.equal(client.inspect().token,null);
  assert.equal(client.saved.has('aster-device-v1'),false);
  await client.runTimer();
  assert.equal(client.elements.get('pair-code').textContent,'654321');
  assert.equal(client.elements.get('paired').hidden,true);
});

test('hidden and departed pages abort requests without generating extra commands', async () => {
  let signal;
  const client = await clientHarness((path,options) => new Promise((resolve,reject) => {
    signal = options.signal;
    signal.addEventListener('abort',() => reject(new Error('aborted')));
  }),'d'.repeat(32));
  client.document.hidden = true;
  client.documentEvents.get('visibilitychange')();
  await client.flush();
  assert.equal(signal.aborted,true);
  assert.equal(client.timers.size,0);
  client.windowEvents.get('pagehide')();
  assert.equal(client.inspect().stopped,true);
  assert.equal(client.calls.length,1);
  assert.ok(client.calls.every(call => call.path !== '/api/device/command'));
});

test('network retries stop after a bounded failure count and native Reconnect resumes', async () => {
  let fail = true;
  const client = await clientHarness(() => {
    if (fail) throw new Error('Network unavailable');
    return response({status:'connected',version:1,display});
  },'d'.repeat(32));
  for (let index = 1; index < 6; index++) await client.runTimer();
  assert.equal(client.inspect().failures,6);
  assert.equal(client.timers.size,0);
  assert.equal(client.elements.get('select').textContent,'Reconnect');
  assert.equal(client.elements.get('select').disabled,false);
  fail = false;
  await client.click('select');
  await client.runTimer();
  assert.equal(client.inspect().failures,0);
  assert.equal(client.elements.get('connection').textContent,'Connected to companion');
});

test('ambiguous network failure replays the same UUID once after a confirming state read', async () => {
  let attempts = 0, delivered = false;
  const client = await clientHarness((path) => {
    if (path === '/api/device/command') {
      attempts++;
      if (attempts === 1) throw new Error('Request never arrived');
      delivered = true;
      return response({commandId:id,status:'queued'});
    }
    return response({status:'connected',version:delivered ? 2 : 1,display,
      ...(delivered ? {commandStatus:{commandId:id,status:'complete'}} : {})});
  },'d'.repeat(32));
  await client.click('select');
  assert.ok(client.inspect().pending);
  await client.runTimer();
  assert.equal(attempts,2);
  const posts = client.calls.filter(call => call.path === '/api/device/command');
  assert.equal(posts[0].options.body,posts[1].options.body);
  assert.equal(client.calls[2].path,'/api/device/state');
  await client.runTimer();
  assert.equal(client.inspect().pending,null);
});

test('reload adopts an already pending device command instead of posting another input', async () => {
  let completed = false;
  const client = await clientHarness(path => {
    assert.ok(path.startsWith('/api/device/state'));
    return response({status:'connected',version:completed ? 2 : 1,display,commandStatus:{commandId:id,status:completed ? 'complete' : 'pending'}});
  },'d'.repeat(32));
  assert.equal(client.inspect().pending.commandId,id);
  await client.click('select');
  assert.equal(client.calls.length,1);
  completed = true;
  await client.runTimer();
  assert.equal(client.inspect().pending,null);
});

test('initial pairing focuses a real action and code rotation is limited to one minute', async () => {
  let starts = 0;
  const client = await clientHarness(() => response({code:++starts === 1 ? '012345' : '123456',secret:'p'.repeat(32),expiresIn:300}));
  assert.equal(client.document.activeElement.id,'refresh-code');
  assert.equal(client.inspect().pairing.expiresAt,61000);
  client.advance(60001);
  await client.runTimer();
  assert.equal(starts,2);
  assert.equal(client.document.activeElement.id,'refresh-code');
});

test('a token offered before wearer approval is never adopted', async () => {
  const client = await clientHarness(path => path === '/api/pair/start' ? response({code:'012345',secret:'p'.repeat(32),expiresIn:60}) : response({status:'paired',deviceToken:'d'.repeat(32)}));
  await client.runTimer();
  assert.equal(client.inspect().token,null);
  assert.equal(client.saved.has('aster-device-v1'),false);
  assert.notEqual(client.document.activeElement,client.document.body);
});

test('Reject retires approval and returns focus to a fresh code without a device pass', async () => {
  let starts = 0;
  const client = await clientHarness(path => path === '/api/pair/start' ? response({code:++starts === 1 ? '012345' : '234567',secret:'p'.repeat(32),expiresIn:60}) : path === '/api/pair/poll' ? response({status:'awaitingApproval',expiresIn:58}) : response({status:'rejected',requiresNewCode:true}));
  await client.runTimer();
  assert.equal(client.historyIndex(),1);
  await client.click('reject');
  assert.equal(JSON.parse(client.calls.at(-1).options.body).approved,false);
  assert.equal(client.historyIndex(),0);
  assert.equal(client.saved.has('aster-device-v1'),false);
  assert.equal(client.document.activeElement.id,'refresh-code');
  await client.runTimer();
  assert.equal(client.elements.get('pair-code').textContent,'234567');
});

test('reload recovers an explicit approval receipt without another approval request', async () => {
  const first = await clientHarness(path => {
    if (path === '/api/pair/start') return response({code:'012345',secret:'p'.repeat(32),expiresIn:60});
    if (path === '/api/pair/poll') return response({status:'awaitingApproval',expiresIn:58});
    throw new Error('Approval response lost');
  });
  await first.runTimer();
  await first.click('approve');
  assert.equal(first.inspect().pairing.approvalRequested,true);
  const second = await clientHarness(path => path === '/api/pair/poll' ? response({status:'paired',deviceToken:'d'.repeat(32)}) : response({status:'connected',version:1,display:{kind:'idle',copy:'Choose on your phone',panelOpen:false,selectDisabled:true}}),null,{sessionValues:[...first.sessionSaved]});
  assert.equal(second.inspect().token,'d'.repeat(32));
  assert.ok(second.calls.every(call => call.path !== '/api/pair/approve'));
  await second.runTimer();
  assert.equal(second.document.activeElement.id,'quiet');
});

test('a remote move that hides Next deliberately focuses the next primary action', async () => {
  let moved = false, commandId = null;
  const client = await clientHarness((path,options) => {
    if (path === '/api/device/command') { const payload=JSON.parse(options.body); assert.equal(payload.command,'down'); moved=true; commandId=payload.commandId; return response({commandId,status:'queued'}); }
    return response({status:'connected',version:moved ? 2 : 1,display:{...display,kind:'menu',choices:[{label:'One'},{label:'Two'}],selectedIndex:moved ? 1 : 0,nextDisabled:moved,previousDisabled:!moved},...(moved ? {commandStatus:{commandId,status:'complete'}} : {})});
  },'d'.repeat(32));
  client.elements.get('next').focus();
  await client.click('next');
  assert.equal(client.elements.get('next').hidden,true);
  assert.equal(client.document.activeElement.id,'select');
  assert.equal(client.elements.get('previous').hidden,false);
});

test('local overflow focuses Next until the final exact part, then the primary action', async () => {
  const copy = ('An exact piece of reviewed meeting wording. ').repeat(12);
  const client = await clientHarness(() => response({status:'connected',version:1,display:{...display,copy,detail:'',nextDisabled:true,panelOpen:true,panelId:id}}),'d'.repeat(32));
  const pages = wearerReadingPages(client.inspect().state.display);
  assert.equal(client.document.activeElement.id,'next');
  for (let index = 1; index < pages.length; index++) {
    await client.click('next');
    assert.equal(client.document.activeElement.id,index === pages.length - 1 ? 'select' : 'next');
  }
  assert.equal(client.elements.get('next').hidden,true);
  assert.equal(client.calls.filter(call => call.path === '/api/device/command').length,0);
});

test('wearer shows at most six usable focus stops and hides unavailable controls', async () => {
  const client = await clientHarness(() => response({status:'connected',version:1,display:{...display,previousDisabled:false,nextDisabled:false,detailsAvailable:true,undoAvailable:true,panelOpen:true,panelId:id}}),'d'.repeat(32));
  const visible = ['quiet','previous','select','next','details','undo'].filter(name => !client.elements.get(name).hidden && !client.elements.get(name).disabled);
  assert.equal(visible.length,6);
  assert.equal(client.elements.has('back'),false);
  assert.deepEqual(commandPayload('details',1,id),{command:'details',version:1,commandId:id});
  assert.deepEqual(commandPayload('undo',1,id),{command:'undo',version:1,commandId:id});
});

test('system Back closes a selected task through one guarded entry and leaves an idle action focused', async () => {
  let closed = false, commandId = null;
  const client = await clientHarness((path,options) => {
    if (path === '/api/device/command') { const payload=JSON.parse(options.body); assert.equal(payload.command,'back'); closed=true; commandId=payload.commandId; return response({commandId,status:'queued'}); }
    return response({status:'connected',version:closed ? 2 : 1,display:closed ? {kind:'idle',copy:'Choose on your phone',panelOpen:false,selectDisabled:true} : {...display,panelOpen:true,panelId:id},...(closed ? {commandStatus:{commandId,status:'complete'}} : {})});
  },'d'.repeat(32));
  assert.equal(client.historyIndex(),1);
  client.history.back();
  await client.flush();
  assert.equal(client.calls.filter(call => call.path === '/api/device/command').length,1);
  assert.equal(client.historyIndex(),0);
  assert.equal(client.history.state,null);
  assert.equal(client.document.activeElement.id,'quiet');
});

test('reload reconciles an obsolete guard without issuing a dead remote Back', async () => {
  const client = await clientHarness(() => response({status:'connected',version:1,display:{kind:'idle',copy:'Choose on your phone',panelOpen:false,selectDisabled:true}}),'d'.repeat(32),{historyState:{'aster-wearer-panel-v1':true}});
  assert.equal(client.historyIndex(),0);
  assert.equal(client.history.state,null);
  assert.ok(client.calls.every(call => call.path.startsWith('/api/device/state')));
  assert.equal(client.document.activeElement.id,'quiet');
});

test('reload and nested reading reuse an existing guard rather than stacking entries', async () => {
  let version = 1;
  const client = await clientHarness(() => response({status:'connected',version:version++,display:{...display,panelOpen:true,panelId:id}}),'d'.repeat(32),{historyState:{'aster-wearer-panel-v1':true}});
  assert.equal(client.historyEntries.length,2);
  await client.runTimer();
  await client.runTimer();
  assert.equal(client.historyEntries.length,2);
  assert.equal(client.historyIndex(),1);
});

test('Back requested during a pending write closes only the same opaque selected panel', async () => {
  let actionId = null, backId = null, completed = false;
  const client = await clientHarness((path,options) => {
    if (path === '/api/device/command') {
      const payload=JSON.parse(options.body);
      if (payload.command === 'select') actionId=payload.commandId;
      else { assert.equal(payload.command,'back'); backId=payload.commandId; }
      return response({commandId:payload.commandId,status:'queued'});
    }
    return response({status:'connected',version:backId ? 3 : completed ? 2 : 1,
      display:backId ? {kind:'idle',copy:'Choose on your phone',panelOpen:false,selectDisabled:true} : {...display,panelOpen:true,panelId:id},
      ...(backId ? {commandStatus:{commandId:backId,status:'complete'}} : actionId ? {commandStatus:{commandId:actionId,status:completed ? 'complete' : 'pending'}} : {})});
  },'d'.repeat(32));
  await client.click('select');
  client.history.back();
  await client.flush();
  assert.equal(client.inspect().deferredBack,id);
  assert.equal(client.calls.filter(call => call.path === '/api/device/command').length,1);
  completed = true;
  await client.runTimer();
  await client.flush();
  assert.deepEqual(client.calls.filter(call => call.path === '/api/device/command').map(call => JSON.parse(call.options.body).command),['select','back']);
  assert.equal(client.historyIndex(),0);
});

test('a phone choosing another panel cancels a deferred Back from the previous selection', async () => {
  let actionId = null, changed = false;
  const client = await clientHarness((path,options) => {
    if (path === '/api/device/command') { actionId=JSON.parse(options.body).commandId; return response({commandId:actionId,status:'queued'}); }
    return response({status:'connected',version:changed ? 2 : 1,display:{...display,panelOpen:true,panelId:changed ? 'another-panel' : id},
      ...(actionId ? {commandStatus:{commandId:actionId,status:changed ? 'complete' : 'pending'}} : {})});
  },'d'.repeat(32));
  await client.click('select');
  client.history.back();
  await client.flush();
  changed = true;
  await client.runTimer();
  assert.equal(client.inspect().deferredBack,null);
  assert.equal(client.calls.filter(call => call.path === '/api/device/command').length,1);
});

function fakeAudio({failResume = false} = {}) {
  const events = {created:0,starts:[],frequencies:[],closed:0};
  class Audio {
    constructor() { events.created++; this.state='suspended'; this.currentTime=0; this.destination={}; }
    resume() { if (failResume) return Promise.reject(new Error('Playback denied')); this.state='running'; return Promise.resolve(); }
    suspend() { this.state='suspended'; return Promise.resolve(); }
    close() { events.closed++; this.state='closed'; return Promise.resolve(); }
    createGain() { return {gain:{setValueAtTime(){},linearRampToValueAtTime(){}},connect(){},disconnect(){}}; }
    createOscillator() { return {frequency:{setValueAtTime(value){events.frequencies.push(value);}},connect(){},disconnect(){},start(time){events.starts.push(time);},stop(){}}; }
  }
  return {Audio,events};
}
const workingCard = {...display,kind:'working',copy:'Looking it up.',selectDisabled:true,nextDisabled:true,panelOpen:true,panelId:id};
const readyCard = {...display,kind:'reading',copy:'A complete sourced answer.',attention:'ready',panelOpen:true,panelId:id};

test('completion attention requires a fresh explicit ready reading after connected work', () => {
  const before = deviceStateUpdate({status:'connected',version:1,display:workingCard}).state;
  const after = deviceStateUpdate({status:'connected',version:2,display:readyCard}).state;
  assert.equal(glassesCore.completionAttention(before,after),true);
  for (const value of [null,{...after,status:'offline'},{...after,version:1},{...after,display:{...after.display,attention:''}},{...after,display:{...after.display,kind:'notice'}}]) assert.equal(glassesCore.completionAttention(before,value),false);
  assert.equal(glassesCore.completionAttention(null,after),false);
});

test('native control priming allows one bounded two-tone chime and pulse per completion', async () => {
  let complete = false;
  const audio = fakeAudio();
  const client = await clientHarness(() => response({status:'connected',version:complete ? 2 : 1,display:complete ? readyCard : workingCard}),'d'.repeat(32),{audioContextClass:audio.Audio});
  assert.equal(audio.events.created,0);
  await client.click('quiet'); await client.click('quiet');
  complete = true;
  await client.runTimer();
  assert.deepEqual(audio.events.frequencies,[660,880]);
  assert.deepEqual(audio.events.starts,[0,0.13]);
  assert.equal(client.elements.get('glass').classList.contains('attention-ready'),true);
  await client.runTimer(); await client.runTimer();
  assert.equal(audio.events.starts.length,2);
  assert.ok(client.calls.every(call => call.path !== '/api/device/command'));
  client.windowEvents.get('pagehide')();
  await client.flush();
  assert.equal(client.elements.get('glass').classList.contains('attention-ready'),false);
  assert.equal(audio.events.closed,1);
});

test('quiet, offline and first resume updates do not chime or pulse', async () => {
  for (const mode of ['quiet','offline','resume']) {
    let complete = false;
    const audio = fakeAudio();
    const client = await clientHarness(() => response({status:complete && mode === 'offline' ? 'offline' : 'connected',version:complete ? 2 : 1,display:complete ? readyCard : workingCard}),'d'.repeat(32),{audioContextClass:audio.Audio});
    await client.click('quiet'); await client.click('quiet');
    if (mode === 'quiet') await client.click('quiet');
    if (mode === 'resume') { client.document.hidden=true; client.documentEvents.get('visibilitychange')(); }
    complete = true;
    if (mode === 'resume') { client.document.hidden=false; client.documentEvents.get('visibilitychange')(); }
    await client.runTimer();
    assert.equal(audio.events.starts.length,0,mode);
    assert.equal(client.elements.get('glass').classList.contains('attention-ready'),false,mode);
  }
});

test('reload of a ready card never creates a completion event', async () => {
  const audio = fakeAudio();
  const client = await clientHarness(() => response({status:'connected',version:2,display:readyCard}),'d'.repeat(32),{audioContextClass:audio.Audio});
  await client.click('quiet'); await client.click('quiet');
  await client.runTimer();
  assert.equal(audio.events.starts.length,0);
  assert.equal(client.elements.get('glass').classList.contains('attention-ready'),false);
});

test('unavailable or denied audio keeps the completion visual and task usable', async () => {
  for (const Audio of [undefined,fakeAudio({failResume:true}).Audio]) {
    let complete = false;
    const client = await clientHarness(() => response({status:'connected',version:complete ? 2 : 1,display:complete ? readyCard : workingCard}),'d'.repeat(32),{audioContextClass:Audio});
    await client.click('quiet'); await client.click('quiet');
    complete = true;
    await client.runTimer();
    assert.equal(client.elements.get('glass').classList.contains('attention-ready'),true);
    assert.equal(client.document.activeElement.id,'select');
    assert.equal(client.inspect().state.display.copy,readyCard.copy);
    assert.ok(client.calls.every(call => call.path !== '/api/device/command'));
  }
});

test('an offline companion backs off to five seconds and returns to fast connected long polling', async () => {
  let connected = false;
  const client = await clientHarness(() => response({status:connected ? 'connected' : 'offline',version:1,display}),'d'.repeat(32));
  const delay = () => Math.min(...[...client.timers.values()].map(timer => timer.delay));
  assert.equal(delay(),2000);const lastCard=client.elements.get('card').innerHTML;
  await client.runTimer();assert.equal(delay(),5000);assert.equal(client.elements.get('card').innerHTML,lastCard);
  await client.runTimer();assert.equal(delay(),5000);assert.equal(client.calls.length,3);assert.ok(client.calls.every(call=>call.path.startsWith('/api/device/state')));
  connected=true;await client.runTimer();assert.equal(delay(),250);assert.equal(client.elements.get('connection').textContent,'Connected to companion');
  await client.runTimer();assert.ok(client.calls.at(-1).path.includes('version=1&wait=8'));assert.equal(delay(),250);
});

test('native Reconnect bypasses the offline polling delay without submitting a command', async () => {
  let connected = false;
  const client = await clientHarness(() => response({status:connected ? 'connected' : 'offline',version:1,display}),'d'.repeat(32));
  await client.runTimer();assert.equal(Math.min(...[...client.timers.values()].map(timer=>timer.delay)),5000);
  connected=true;await client.click('select');assert.equal(Math.min(...[...client.timers.values()].map(timer=>timer.delay)),250);
  await client.runTimer();assert.equal(client.elements.get('connection').textContent,'Connected to companion');assert.equal(client.calls.filter(call=>call.path==='/api/device/command').length,0);
});
