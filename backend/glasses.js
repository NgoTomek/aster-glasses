import {capability, commandOutcome, commandPayload, completionAttention, deviceStateUpdate, glassesCardHTML, pairingCode, wearerReadingPages, WearerHistoryGuard} from './glasses-core.js';
import {initInputDebug} from './input-debug.js';
import {WearerAssistant, assistantView, assistantViewHTML} from './wearer-assistant.js';

const DEVICE_KEY = 'aster-device-v1', QUIET_KEY = 'aster-quiet-v1';
const PAIR_KEY = 'aster-pair-pending-v1';
const POLL_MS = 2000, MAX_FAILURES = 6;
const WAKE_MS = 250, OFFLINE_POLL_MS = 5000;
const $ = id => document.getElementById(id);
const storage = {
  get(key) { try { return localStorage.getItem(key); } catch { return null; } },
  put(key, value) { try { localStorage.setItem(key, value); } catch {} },
  remove(key) { try { localStorage.removeItem(key); } catch {} },
};
const session = {
  get() { try { return JSON.parse(sessionStorage.getItem(PAIR_KEY)); } catch { return null; } },
  put(value) { try { sessionStorage.setItem(PAIR_KEY, JSON.stringify(value)); } catch {} },
  remove() { try { sessionStorage.removeItem(PAIR_KEY); } catch {} },
};
function restorePairing() {
  const saved = session.get(), deadline = saved?.approvalRequested ? saved.recoveryUntil : saved?.expiresAt;
  if (!saved || !pairingCode(saved.code) || !capability(saved.secret) || !Number.isFinite(deadline) ||
      deadline <= Date.now() || deadline > Date.now() + 60000) { session.remove(); return null; }
  return {...saved, approvalBusy:false};
}
let token = capability(storage.get(DEVICE_KEY)), pairing = token ? null : restorePairing(), state = null, pending = null;
let quiet = storage.get(QUIET_KEY) === 'true', timer = null, failures = 0, stopped = false, epoch = 0;
let transport = 'connecting', renderedVersion = -1, renderedDisplay = null, warning = '', lastRequest = 0;
let localPage = 0, displayedVersion = -1;
let tickRunning = false, offlinePolls = 0;
let uncertain = false, replayCount = 0;
let focusRevision = '', deferredBack = null;
let audioContext = null, attentionTimer = null, lastAttentionVersion = -1, attentionMayRun = true;
const attentionAudioNodes = new Set();
const requests = new Set();
let inputDebug = initInputDebug();
const panelGuard = new WearerHistoryGuard(window.history, systemBack);
let assistantMode = true, assistantRenderKey = '', composing = false, assistantAttention = 1000000;
const assistant = $('assistant') ? new WearerAssistant({
  getToken:()=>token, fetchImpl:(...args)=>fetch(...args),
  idFactory:()=>crypto.randomUUID(),
  clock:{setTimeout:(callback,delay)=>setTimeout(callback,delay),clearTimeout:handle=>clearTimeout(handle)},
  streamEndpoint:document.querySelector('meta[name="aster-device-stream-endpoint"]')?.getAttribute('content'),
  onChange:()=>render(), onRevoke:()=>disconnect(),
  onCompanion:()=>{ assistantMode=false; epoch++; failures=0; state=null; pending=null; transport='connecting'; render(true); schedule(WAKE_MS); },
  onReady:()=>{ if(assistantMode) announceReady(++assistantAttention); },
}) : null;
let wakeSentinel=null,wakePending=null,wakeGeneration=0,wakeAttempt=-1,wakeWanted=false;

function wantsScreenWakeLock(){
  return Boolean(token&&assistant&&assistantMode&&assistant.state.enabled&&!quiet&&!stopped&&!document.hidden&&
    !['loading','legacy','setup-error','companion'].includes(assistant.state.phase));
}

function releaseScreenWakeLock(sentinel){
  try{void Promise.resolve(sentinel?.release()).catch(()=>{});}catch{}
}

/** Optional foreground hint to the browser; never a hardware or background promise. */
function syncScreenWakeLock(retry=false){
  const wanted=wantsScreenWakeLock();
  if(wanted!==wakeWanted){wakeWanted=wanted;wakeGeneration++;}
  if(!wanted){const sentinel=wakeSentinel;wakeSentinel=null;if(sentinel)releaseScreenWakeLock(sentinel);return;}
  if(wakeSentinel&&!wakeSentinel.released||wakePending)return;
  wakeSentinel=null;
  if(wakeAttempt===wakeGeneration&&!retry)return;
  let api;try{api=window.navigator?.wakeLock;}catch{return;}
  if(typeof api?.request!=='function')return;
  const acquisition={generation:wakeGeneration};wakePending=acquisition;wakeAttempt=wakeGeneration;
  let request;try{request=api.request('screen');}catch{wakePending=null;return;}
  void Promise.resolve(request).then(sentinel=>{
    if(acquisition.generation!==wakeGeneration||!wakeWanted||!wantsScreenWakeLock()){releaseScreenWakeLock(sentinel);return;}
    if(!sentinel||sentinel.released)return;
    wakeSentinel=sentinel;
    sentinel.addEventListener?.('release',()=>{if(wakeSentinel===sentinel)wakeSentinel=null;});
  }).catch(()=>{}).finally(()=>{
    if(wakePending!==acquisition)return;
    wakePending=null;
    if(acquisition.generation!==wakeGeneration&&wakeWanted&&wantsScreenWakeLock())syncScreenWakeLock();
  });
}

function primeAudio() {
  const Audio = window.AudioContext || window.webkitAudioContext;
  if (!Audio) return;
  try {
    audioContext ||= new Audio();
    if (audioContext.state === 'suspended') void audioContext.resume().catch(() => {});
  } catch {}
}

function silenceAttention() {
  clearTimeout(attentionTimer); attentionTimer = null;
  document.querySelector('.glass').classList.remove('attention-ready');
  for (const oscillator of attentionAudioNodes) { try { oscillator.stop(); oscillator.disconnect(); } catch {} }
  attentionAudioNodes.clear();
  try { if (audioContext?.state === 'running') void audioContext.suspend().catch(() => {}); } catch {}
}

function announceReady(version) {
  if (version === lastAttentionVersion || document.hidden || quiet || stopped) return;
  lastAttentionVersion = version;
  const glass = document.querySelector('.glass');
  glass.classList.add('attention-ready');
  clearTimeout(attentionTimer);
  attentionTimer = setTimeout(() => { glass.classList.remove('attention-ready'); attentionTimer = null; },900);
  if (audioContext?.state !== 'running') return;
  for (const [index,frequency] of [660,880].entries()) {
    try {
      const oscillator = audioContext.createOscillator(), gain = audioContext.createGain();
      const start = audioContext.currentTime + index * 0.13, end = start + 0.11;
      oscillator.frequency.setValueAtTime(frequency,start);
      gain.gain.setValueAtTime(0.0001,start);
      gain.gain.linearRampToValueAtTime(0.06,start + 0.015);
      gain.gain.linearRampToValueAtTime(0.0001,end);
      oscillator.connect(gain); gain.connect(audioContext.destination);
      attentionAudioNodes.add(oscillator);
      oscillator.onended = () => { attentionAudioNodes.delete(oscillator); try { oscillator.disconnect(); gain.disconnect(); } catch {} };
      oscillator.start(start); oscillator.stop(end);
    } catch {}
  }
}

async function request(path, {method = 'GET', body, deviceToken = null} = {}) {
  const controller = new AbortController();
  requests.add(controller);
  const timeout = setTimeout(() => controller.abort(), 12000);
  try {
    const response = await fetch(path, {method, signal:controller.signal, credentials:'same-origin', cache:'no-store',
      headers:{...(body ? {'Content-Type':'application/json'} : {}), ...(deviceToken ? {'X-Aster-Device':deviceToken} : {})},
      ...(body ? {body:JSON.stringify(body)} : {})});
    const data = await response.json().catch(() => null);
    if (!response.ok) throw Object.assign(new Error('Request failed'), {status:response.status, data});
    return data;
  } finally {
    clearTimeout(timeout);
    requests.delete(controller);
  }
}

function nativeFocus(id) {
  const target = $(id);
  if (target && !target.hidden && !target.disabled) target.focus({preventScroll:true});
}

function settleFocus(key, preferred, force = false) {
  const active = document.activeElement;
  const usable = active && (['approve','reject','refresh-code','retry','quiet','previous','select','next','details','undo','companion-home','assistant-question','assistant-web-search','assistant-use-saved','assistant-send'].includes(active.id) || active.dataset?.assistantAction) && !active.hidden && !active.disabled;
  if (force || key !== focusRevision || !usable) {
    for (const id of preferred) if ($(id) && !$(id).hidden && !$(id).disabled) { nativeFocus(id); break; }
  }
  focusRevision = key;
}

function render(forceFocus = false) {
  syncScreenWakeLock();
  const paired = Boolean(token);
  $('pairing').hidden = paired;
  $('paired').hidden = !paired;
  $('quiet').hidden = !paired;
  $('quiet').textContent = quiet ? 'Resume' : 'Quiet';
  $('quiet').setAttribute('aria-pressed', String(quiet));
  document.querySelector('.glass').classList.toggle('is-quiet', paired && quiet);
  $('connection').textContent = paired ? transport === 'connected' ? 'Connected to companion' : transport === 'offline' ? 'Companion offline' : transport === 'connecting' ? 'Connecting to companion' : 'Connection paused' : 'Web pairing';
  $('connection').dataset.connected = String(paired && transport === 'connected');
  $('retry').hidden = paired || failures < MAX_FAILURES;
  for (const id of ['approve','reject','refresh-code']) $(id).hidden = paired;
  for (const id of ['previous','select','next','details','undo']) if (!paired) $(id).hidden = true;
  if(assistant){$('assistant').hidden=!(paired&&assistantMode&&!quiet);$('companion-home').hidden=true;}
  if (!paired) {
    const approval = pairing?.phase === 'approval', checking = approval && pairing.approvalRequested;
    const validCode = pairing && !approval && Date.now() < pairing.expiresAt;
    $('pair-heading').textContent = approval ? checking ? 'Connecting.' : pairing.assistant ? 'Approve assistant access?' : 'Approve display access?' : validCode ? 'Authenticate on the web.' : failures >= MAX_FAILURES ? 'Connection paused.' : 'One small step.';
    $('pair-code').hidden = !validCode || approval;
    $('pair-code').textContent = validCode ? pairing.code : '';
    $('pair-code').setAttribute('aria-label', validCode ? `Pairing code ${pairing.code.split('').join(' ')}` : 'Pairing code');
    $('pair-copy').textContent = failures >= MAX_FAILURES ? 'Use Try again when you are ready.' : approval ? checking ? 'Checking your approval…' : pairing.assistant ? 'Allow Aster to answer, research and save notes from your glasses.' : 'Only the task you choose will appear here.' : validCode ? 'Aster on the web → Connect glasses.' : 'Getting a pairing code…';
    $('approval').hidden = !approval || checking;
    $('approve').hidden = !approval || checking;
    $('reject').hidden = !approval || checking;
    $('approve').setAttribute('aria-disabled',String(Boolean(pairing?.approvalBusy)));
    $('reject').setAttribute('aria-disabled',String(Boolean(pairing?.approvalBusy)));
    $('refresh-code').hidden = approval && !checking || failures >= MAX_FAILURES;
    $('refresh-code').textContent = checking ? 'Check connection' : 'New code';
    panelGuard.reconcile(approval && !checking);
    settleFocus(`pair:${approval}:${checking}:${failures >= MAX_FAILURES}`,approval && !checking ? ['approve','reject'] : ['retry','refresh-code'],forceFocus);
    return;
  }
  $('approval').hidden = true;
  if(assistant&&assistantMode){renderAssistant(forceFocus);return;}
  if(assistant){$('companion-home').hidden=quiet;document.querySelector('.glass-bottom').hidden=false;}
  $('quiet-view').hidden = !quiet;
  $('card').hidden = quiet;
  const display = state?.display;
  if (state?.version !== displayedVersion) { localPage = 0; displayedVersion = state?.version ?? -1; }
  const pages = wearerReadingPages(display);
  localPage = Math.max(0, Math.min(localPage, pages.length - 1));
  const reading = pages[localPage] || null;
  const cardKey = `${state?.version ?? -1}:${localPage}`;
  if (cardKey !== renderedVersion || display !== renderedDisplay) {
    $('card').innerHTML = glassesCardHTML(reading);
    renderedVersion = cardKey;
    renderedDisplay = display;
  }
  const offline = transport !== 'connected';
  const paused = failures >= MAX_FAILURES;
  const message = warning || (paused ? 'Connection paused. Use Reconnect to continue.' : offline ? 'Your last card is kept. Waiting for the companion.' : pending ? 'Waiting for companion…' : '');
  $('notice').textContent = message;
  $('notice').hidden = !message || quiet;
  $('card').setAttribute('aria-busy', String(Boolean(pending)));
  const choices = display?.choices || [];
  const idle = display?.kind === 'idle';
  $('position').textContent = display ? choices.length ? `${display.selectedIndex + 1} / ${choices.length}` : `${display.page + 1} / ${display.total}${pages.length > 1 ? ` · Part ${localPage + 1} / ${pages.length}` : ''}` : '';
  $('select').textContent = paused || offline ? 'Reconnect' : pending ? 'Waiting…' : display?.selectLabel || 'Waiting';
  $('details').textContent = display?.detailsLabel || 'Details';
  $('undo').textContent = display?.undoLabel || 'Undo';
  const controls = {
    previous:offline || !display || idle || Boolean(pending) || localPage === 0 && display.previousDisabled !== false,
    next:offline || !display || idle || Boolean(pending) || localPage === pages.length - 1 && display.nextDisabled !== false,
    select:!offline && (!display || display.selectDisabled || idle || Boolean(pending)),
    details:offline || !display?.detailsAvailable || Boolean(pending),
    undo:offline || !display?.undoAvailable || Boolean(pending),
  };
  for (const [id, unavailable] of Object.entries(controls)) {
    const button = $(id);
    button.hidden = quiet || Boolean(unavailable);
    button.disabled = button.hidden;
    button.setAttribute('aria-disabled', String(button.disabled || Boolean(pending) && !(paused && id === 'select')));
  }
  if(assistant)$('companion-home').hidden=quiet||Object.values(controls).filter(unavailable=>!unavailable).length>=5;
  panelGuard.reconcile(Boolean(assistant || display?.panelOpen || quiet), Boolean(assistant || state));
  const preferred = quiet || idle ? ['quiet','undo','select'] : localPage < pages.length - 1 ? ['next','select','details','undo','previous','quiet'] : ['select','details','undo','next','previous','quiet'];
  settleFocus(`device:${state?.version}:${localPage}:${quiet}:${pending?.commandId || ''}:${warning}:${transport}`,preferred,forceFocus);
}

function renderAssistant(forceFocus=false){
  const view=assistantView(assistant), phase=assistant.state.phase;
  $('connection').textContent=phase==='loading'?'Checking connection':phase==='legacy'?'New connection needed':phase==='setup-error'?'Connection paused':'Your assistant';
  $('connection').dataset.connected=String(assistant.state.enabled);
  $('quiet-view').hidden=!quiet;$('card').hidden=true;$('notice').hidden=true;
  document.querySelector('.glass-bottom').hidden=true;
  $('assistant').hidden=quiet;
  const compose=phase==='compose';$('assistant-form').hidden=!compose;$('assistant-body').hidden=compose;
  if(!compose)composing=false;
  if(compose){
    const current=assistant.state;
    $('assistant-compose-label').textContent=current.followUp?'Follow up':current.mode==='research'?'Research':'Ask Aster';
    $('assistant-context-notice').textContent=current.followUp?current.followUpClipped?'Includes excerpts of your last question and answer.':'Includes your last question and answer.':'';
    if(!composing&&$('assistant-question').value!==current.question)$('assistant-question').value=current.question;
    $('assistant-saved-toggle').hidden=!current.saved.length;
    $('assistant-use-saved').checked=current.useSaved;
    $('assistant-web-toggle').hidden=!current.followUp;
    $('assistant-web-search').checked=current.mode==='research';
    $('assistant-options').hidden=!current.followUp&&!current.saved.length;
    $('assistant-compose-notice').textContent=current.notice;
    $('assistant-send').textContent=current.followUp?current.mode==='research'?'Research follow-up':'Send follow-up':current.mode==='research'?'Research':'Ask Aster';
    $('assistant-compose-home').textContent=current.followUp?'Back to answer':'Home';
    $('assistant-compose-home').dataset.assistantAction=current.followUp?'cancel':'home';
    $('assistant-send').disabled=current.busy||!current.configured||!current.question.trim();
  }else{
    const key=JSON.stringify([view.phase,view.title,view.position,view.controls,view.busy]);
    if(key!==assistantRenderKey){$('assistant-body').innerHTML=assistantViewHTML(view);assistantRenderKey=key;}
    else for(const [id,value] of [['assistant-label',view.label],['assistant-copy',view.copy],['assistant-notice',view.notice],['assistant-position',view.position]])if($(id))$(id).textContent=value;
  }
  panelGuard.reconcile(quiet||!['home','loading'].includes(phase));
  settleFocus(`assistant:${phase}:${assistant.state.page}:${assistant.state.selected}:${quiet}:${view.busy}`,quiet||view.busy&&phase!=='working'?['quiet']:compose?['assistant-question']:[view.focus,'assistant-main','assistant-home','quiet'],forceFocus);
}

function assistantHome(){
  if(!assistant||!token)return;
  epoch++;for(const controller of requests)controller.abort();clearTimeout(timer);timer=null;
  assistantMode=true;state=null;pending=null;warning='';assistantRenderKey='';
  void assistant.load();
}

function pollingDelay() {
  if(!token||!state)return POLL_MS;
  if(transport!=='offline')return WAKE_MS;
  return offlinePolls>1?OFFLINE_POLL_MS:POLL_MS;
}

function schedule(delay = pollingDelay()) {
  clearTimeout(timer);
  timer = null;
  if (stopped || document.hidden || failures >= MAX_FAILURES || token&&assistant&&assistantMode) return;
  const minimum = token ? WAKE_MS : POLL_MS;
  timer = setTimeout(tick, Math.max(minimum, delay, lastRequest + minimum - Date.now()));
}

function disconnect() {
  assistant?.clearSession();assistant?.suspend();assistantMode=true;assistantRenderKey='';composing=false;
  epoch++;
  token = null; pairing = null; state = null; pending = null;
  renderedVersion = -1; renderedDisplay = null; warning = '';
  localPage = 0; displayedVersion = -1;
  uncertain = false; replayCount = 0;
  deferredBack = null; session.remove();
  lastAttentionVersion = -1; attentionMayRun = false; silenceAttention();
  storage.remove(DEVICE_KEY);
  transport = 'connecting'; failures = 0; offlinePolls = 0;
  for (const controller of requests) controller.abort();
  render(true);
  schedule(POLL_MS);
}

function receive(data) {
  const update = deviceStateUpdate(data, state);
  if (!update) throw new Error('Invalid display response');
  if (update.stale) return;
  const ready = attentionMayRun && transport === 'connected' && completionAttention(state,update.state);
  state = update.state;
  transport = state.status;
  offlinePolls = transport === 'offline' ? offlinePolls + 1 : 0;
  if (ready) announceReady(state.version);
  attentionMayRun = state.status === 'connected';
  if (pending) {
    const outcome = commandOutcome(state.commandStatus, pending.commandId);
    if (outcome) uncertain = false;
    if (outcome === 'complete' || outcome === 'rejected') {
      pending = null;
      warning = outcome === 'rejected' ? 'The card changed. Please try again.' : '';
    } else if (!outcome && state.version > pending.version) {
      pending = null; uncertain = false;
      warning = 'The card changed. Please try again.';
    }
  } else if (state.commandStatus && commandOutcome(state.commandStatus, state.commandStatus.commandId) === 'pending' &&
      commandPayload('select', state.version, state.commandStatus.commandId)) {
    pending = {commandId:state.commandStatus.commandId, version:state.version, restored:true};
  }
  if (deferredBack) {
    if (!state.display?.panelOpen || state.display.panelId !== deferredBack) deferredBack = null;
    else if (!pending && transport === 'connected') { deferredBack = null; void sendCommand('back'); }
  }
}

function leaveQuiet() {
  quiet=false;storage.put(QUIET_KEY,'false');
  if(token&&assistant&&assistantMode&&!document.hidden&&!stopped&&!assistant.state.busy&&assistant.state.phase==='setup-error')void assistant.resume();
  render(true);
}

function systemBack() {
  if (!token) {
    if (pairing?.phase === 'approval' && !pairing.approvalRequested) void approvePair(false);
    return;
  }
  if(assistant){
    if(quiet){leaveQuiet();return;}
    if(assistantMode){assistant.back();render(true);return;}
    assistantHome();return;
  }
  quiet = false; storage.put(QUIET_KEY,'false');
  if (state?.display?.panelOpen) {
    if (pending || transport !== 'connected') deferredBack = state.display.panelId || null;
    else void sendCommand('back');
  }
  render(true);
}

function acceptPair(result) {
  if (!pairing?.approvalRequested) throw new Error('Wearer approval is required');
  const granted = capability(result?.deviceToken);
  if (!granted || result?.status !== 'paired') throw new Error('Invalid device response');
  clearTimeout(timer);timer=null;
  assistant?.clearSession();
  epoch++;
  token = granted; pairing = null; state = null; pending = null; warning = '';
  deferredBack = null; failures = 0; offlinePolls = 0; transport = 'connecting';
  session.remove(); storage.put(DEVICE_KEY,token);
  for (const controller of requests) controller.abort();
  assistantMode=true;assistantRenderKey='';
  render(true);if(assistant)void assistant.load();else schedule(WAKE_MS);
}

async function approvePair(approved) {
  if (token || !pairing || pairing.phase !== 'approval' || pairing.approvalBusy || pairing.approvalRequested || stopped || document.hidden) return;
  if (Date.now() >= pairing.expiresAt) { renewCode(); return; }
  const generation = epoch, secret = pairing.secret;
  pairing.approvalBusy = true;
  pairing.approvalRequested = approved;
  if (approved) pairing.recoveryUntil = Date.now() + 60000;
  session.put(pairing); render(true);
  try {
    const result = await request('/api/pair/approve', {method:'POST', body:{secret,approved}});
    if (generation !== epoch || stopped) return;
    if (approved) { acceptPair(result); return; }
    if (result?.status !== 'rejected') throw new Error('Invalid rejection response');
    pairing = null; session.remove(); failures = 0; warning = '';
  } catch (error) {
    if (generation !== epoch || stopped) return;
    if ([400,401,403,404,410,422].includes(error.status)) { pairing = null; session.remove(); }
    else warning = 'Checking your connection…';
  } finally {
    if (generation === epoch && !stopped) {
      if (pairing) { pairing.approvalBusy = false; session.put(pairing); }
      render(true); schedule(POLL_MS);
    }
  }
}

function renewCode() {
  if (token) return;
  if (pairing?.approvalRequested) { retry(); return; }
  epoch++;
  for (const controller of requests) controller.abort();
  pairing = null; session.remove(); failures = 0; warning = '';
  render(true); schedule(POLL_MS);
}

async function recoverPending(generation) {
  if (!pending || !uncertain || pending.restored || state?.status !== 'connected' ||
      commandOutcome(state.commandStatus, pending.commandId) !== null) return;
  if (replayCount >= 1) {
    failures = MAX_FAILURES; transport = 'paused';
    warning = 'Connection paused. Use Reconnect to check your action.';
    return;
  }
  const payload = commandPayload(pending.command, pending.version, pending.commandId);
  if (!payload) return;
  replayCount++;
  try {
    const result = await request('/api/device/command', {method:'POST', body:payload, deviceToken:token});
    if (generation !== epoch || stopped) return;
    const outcome = commandOutcome(result?.commandStatus || result, payload.commandId);
    if (outcome) uncertain = false;
    if (outcome === 'complete' || outcome === 'rejected') {
      pending = null;
      warning = outcome === 'rejected' ? 'The card changed. Please try again.' : '';
    }
  } catch (error) {
    if (generation !== epoch || stopped) return;
    if ([401,403].includes(error.status)) { disconnect(); return; }
    if ([400,404,409,410,422,429].includes(error.status)) {
      pending = null; uncertain = false;
      warning = 'The card changed. Please try again.';
      return;
    }
    throw error;
  }
}

async function tick() {
  timer = null;
  if (stopped || document.hidden || failures >= MAX_FAILURES || tickRunning) return;
  tickRunning = true;
  const generation = epoch;
  lastRequest = Date.now();
  try {
    if (!token) {
      const deadline = pairing?.approvalRequested ? pairing.recoveryUntil : pairing?.expiresAt;
      if (!pairing || Date.now() >= deadline) {
        pairing = null;
        session.remove();
        render();
        const result = await request('/api/pair/start', {method:'POST', body:{}});
        if (generation !== epoch || stopped || document.hidden) return;
        const code = pairingCode(result?.code), secret = capability(result?.secret);
        if (!code || !secret || !Number.isFinite(result.expiresIn) || result.expiresIn <= 0 || result.expiresIn > 3600) throw new Error('Invalid pairing response');
        pairing = {code, secret, phase:'waiting', expiresAt:Date.now() + Math.min(60,result.expiresIn) * 1000, approvalRequested:false, approvalBusy:false};
        session.put(pairing);
      } else {
        const result = await request('/api/pair/poll', {method:'POST', body:{secret:pairing.secret}});
        if (generation !== epoch || stopped || document.hidden) return;
        if (result?.status === 'paired') {
          acceptPair(result); return;
        } else if (['expired','revoked','rejected'].includes(result?.status)) { pairing = null; session.remove(); }
        else if (result?.status === 'awaitingApproval') {
          pairing.phase = 'approval';
          pairing.assistant = result.assistant===true;
          if (Number.isFinite(result.expiresIn) && result.expiresIn > 0) pairing.expiresAt = Math.min(pairing.expiresAt,Date.now() + Math.min(60,result.expiresIn) * 1000);
          session.put(pairing);
        } else if (result?.status !== 'waiting') throw new Error('Invalid pairing response');
      }
    } else {
      if(assistant&&assistantMode){if(assistant.state.phase==='loading'&&!assistant.state.enabled)await assistant.load();return;}
      const path = state && !uncertain ? `/api/device/state?version=${state.version}&wait=8` : '/api/device/state';
      const result = await request(path, {deviceToken:token});
      if (generation !== epoch || stopped || document.hidden) return;
      receive(result);
      await recoverPending(generation);
      if (generation !== epoch || stopped || document.hidden) return;
    }
    if (failures < MAX_FAILURES) failures = 0;
    render();
    schedule();
  } catch (error) {
    if (generation !== epoch || stopped || document.hidden) return;
    if (token && [401,403].includes(error.status)) {
      disconnect();
      schedule();
      return;
    }
    if (!token && pairing && [404,410].includes(error.status)) {
      pairing = null; failures = 0;
    } else {
      failures++;
      transport = 'paused';
    }
    render();
    schedule(Math.min(15000, POLL_MS * 2 ** Math.max(0, failures - 1)));
  } finally {
    tickRunning = false;
  }
}

async function sendCommand(command) {
  if (!token || !state?.display || pending || quiet || transport !== 'connected' || stopped || document.hidden) return;
  const control = {up:'previous', down:'next', select:'select', details:'details', undo:'undo'}[command];
  if (command === 'back' ? !state.display.panelOpen : !control || $(control).disabled || $(control).hidden) return;
  const pages = wearerReadingPages(state.display);
  if (command === 'up' && localPage > 0) { localPage--; render(true); return; }
  if (command === 'down' && localPage < pages.length - 1) { localPage++; render(true); return; }
  const payload = commandPayload(command, state.version, crypto.randomUUID());
  if (!payload) return;
  const generation = epoch, deviceToken = token;
  pending = payload; warning = ''; uncertain = false; replayCount = 0;
  render();
  try {
    const result = await request('/api/device/command', {method:'POST', body:payload, deviceToken});
    if (generation !== epoch || stopped) return;
    if (result?.display && Number.isSafeInteger(result.version)) receive(result);
    const outcome = commandOutcome(result?.commandStatus || result, payload.commandId);
    if (outcome === 'complete' || outcome === 'rejected') {
      pending = null;
      warning = outcome === 'rejected' ? 'The card changed. Please try again.' : '';
    }
    if (pending && !document.hidden) {
      const latest = await request('/api/device/state', {deviceToken});
      if (generation === epoch && !stopped) receive(latest);
    }
  } catch (error) {
    if (generation !== epoch || stopped) return;
    if ([401,403].includes(error.status)) disconnect();
    else if ([400,404,409,410,422,429].includes(error.status)) {
      pending = null;
      warning = 'The card changed. Please try again.';
    } else { uncertain = true; warning = 'Checking your action with the companion…'; }
  } finally {
    if (generation === epoch && !stopped) { render(true); schedule(); }
  }
}

function retry() {
  failures = 0; warning = ''; offlinePolls = 0; transport = 'connecting';
  replayCount = 0;
  render(); schedule();
}

for (const button of document.querySelectorAll('[data-command]')) button.addEventListener('click', () => {
  primeAudio();
  if (button.id === 'select' && (failures >= MAX_FAILURES || transport !== 'connected')) retry();
  else sendCommand(button.dataset.command);
});
$('retry').addEventListener('click', retry);
$('refresh-code').addEventListener('click', renewCode);
$('approve').addEventListener('click', () => { primeAudio(); void approvePair(true); });
$('reject').addEventListener('click', () => approvePair(false));
$('quiet').addEventListener('click', () => {
  primeAudio();
  if(quiet){leaveQuiet();return;}
  quiet=true;storage.put(QUIET_KEY,'true');render(true);
  composing=false;silenceAttention();
});
if(assistant){
  $('assistant').addEventListener('click',event=>{
    const control=event.target.closest?.('[data-assistant-action]');if(!control||control.disabled||document.hidden||stopped)return;
    primeAudio();const action=control.dataset.assistantAction;
    if(action==='ask'||action==='research')assistant.compose(action==='research'?'research':'context');
    else if(action==='follow-up')assistant.followUp();else if(action==='return-answer')assistant.returnAnswer();
    else if(action==='home')assistant.home();else if(action==='cancel')assistant.back();
    else if(action==='saved')void assistant.showSaved();else if(action==='read')assistant.readNote();
    else if(action==='previous')assistant.move(-1);else if(action==='next')assistant.move(1);
    else if(action==='save')void assistant.save();else if(action==='delete')void assistant.deleteNote();else if(action==='undo')void assistant.undo();
    else if(action==='companion')assistant.companion();else if(action==='retry')void assistant.resume();else if(action==='reconnect')disconnect();
  });
  const question=$('assistant-question');
  question.addEventListener('compositionstart',()=>{composing=true;});
  question.addEventListener('compositionend',()=>{composing=false;assistant.setQuestion(question.value);});
  for(const type of ['input','change'])question.addEventListener(type,event=>{if(!composing&&!event.isComposing)assistant.setQuestion(question.value);});
  $('assistant-use-saved').addEventListener('change',()=>assistant.setUseSaved($('assistant-use-saved').checked));
  $('assistant-web-search').addEventListener('change',()=>assistant.setWebSearch($('assistant-web-search').checked));
  $('assistant-form').addEventListener('submit',event=>{event.preventDefault();if(composing||event.isComposing||document.hidden||stopped)return;primeAudio();assistant.setQuestion(question.value);void assistant.ask();});
  $('companion-home').addEventListener('click',assistantHome);
}
window.addEventListener('popstate', event => panelGuard.pop(event.state));
let onlineRecoveryPending=false;
window.addEventListener('online',event=>{
  if(event.isTrusted!==true||!token||!assistant||!assistantMode||document.hidden||stopped||quiet||onlineRecoveryPending||assistant.state.phase!=='setup-error'||assistant.state.busy)return;
  onlineRecoveryPending=true;
  const settled=()=>{onlineRecoveryPending=false;};
  void assistant.resume().then(settled,settled);
});
document.addEventListener('click',event=>{if(event.isTrusted===true)syncScreenWakeLock(true);});
document.addEventListener('visibilitychange', () => {
  clearTimeout(timer); timer = null;
  if (document.hidden) {
    composing=false;
    assistant?.suspend();
    syncScreenWakeLock();
    attentionMayRun = false; silenceAttention();
    for (const controller of requests) controller.abort();
  }
  else if (!stopped) {
    const deadline = pairing?.approvalRequested ? pairing.recoveryUntil : pairing?.expiresAt;
    if (pairing && Date.now() >= deadline) { pairing = null; session.remove(); }
    if(token&&assistant&&assistantMode)void assistant.resume();
    render(true);if(!(token&&assistant&&assistantMode))schedule();
  }
});
window.addEventListener('pagehide', () => {
  composing=false;
  assistant?.suspend();
  stopped = true; clearTimeout(timer); timer = null;
  syncScreenWakeLock();
  for (const controller of requests) controller.abort();
  inputDebug.dispose();
  attentionMayRun = false; silenceAttention();
  try { void audioContext?.close().catch(() => {}); } catch {}
  audioContext = null;
});
window.addEventListener('pageshow', event => {
  if (event.persisted) { stopped = false; inputDebug = initInputDebug(); if(token&&assistant&&assistantMode)void assistant.resume(); render(true);if(!(token&&assistant&&assistantMode))schedule(); }
});
render(true);
if (!document.hidden) tick();
