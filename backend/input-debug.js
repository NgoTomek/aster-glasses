const observers=new WeakMap();
const NAV_KEYS=new Set(['Enter','ArrowUp','ArrowDown','ArrowLeft','ArrowRight','Escape','Tab','Home','End','PageUp','PageDown']);
const FOCUS_TAGS=new Set(['BUTTON','INPUT','TEXTAREA','SELECT','A','DIALOG','BODY','HTML','MAIN','DIV']);

/** Opt-in, transient input observations. This never changes input, focus, or history. */
export function initInputDebug({window:win=globalThis.window,document:doc=globalThis.document,maxEvents=5,
  now=()=>win?.performance?.now?.()??0}={}){
  let enabled=false;
  try{enabled=new URLSearchParams(win?.location?.search??'').get('debug')==='input';}catch{}
  if(!enabled||!doc?.body||!win?.addEventListener)return Object.freeze({enabled:false,dispose(){}});
  if(observers.has(doc))return observers.get(doc);
  const limit=Number.isSafeInteger(maxEvents)?Math.max(3,Math.min(6,maxEvents)):5;
  const overlay=doc.createElement('aside');
  overlay.setAttribute('aria-hidden','true');overlay.setAttribute('data-input-debug','');
  overlay.style.cssText='position:fixed;bottom:96px;right:6px;z-index:2147483647;pointer-events:none;user-select:none;max-width:min(180px,32vw);padding:5px 7px;border:1px solid #53644b;border-radius:3px;background:rgba(0,0,0,.72);color:#e6f3df;font:10px/1.3 ui-monospace,SFMono-Regular,monospace;white-space:pre;overflow:hidden;';
  const lines=[];let disposed=false,start=0;
  try{start=now();}catch{}
  const render=()=>{overlay.textContent=['Input debug',...lines].join('\n');};
  const observe=label=>{
    if(disposed)return;
    let time=0;try{time=Math.max(0,(now()-start)/1000);}catch{}
    lines.push(`${Number.isFinite(time)?time.toFixed(1):'0.0'} ${label}`);
    if(lines.length>limit)lines.shift();render();
  };
  const key=event=>observe(`key ${NAV_KEYS.has(event.key)?event.key:'other'}`);
  const click=event=>observe(`click detail=${Number.isSafeInteger(event.detail)&&event.detail>=0?event.detail:'?'}`);
  const focus=event=>observe(`focus ${FOCUS_TAGS.has(event.target?.tagName)?event.target.tagName.toLowerCase():'element'}`);
  const popstate=()=>observe('popstate');
  const visibility=()=>observe(`visibility ${doc.visibilityState==='visible'?'visible':doc.visibilityState==='hidden'?'hidden':'other'}`);
  const listeners=[[doc,'keydown',key],[doc,'click',click],[doc,'focusin',focus],[win,'popstate',popstate],[doc,'visibilitychange',visibility]];
  const options={capture:false,passive:true};
  render();doc.body.appendChild(overlay);
  for(const [target,type,handler] of listeners)target.addEventListener(type,handler,options);
  const instance=Object.freeze({enabled:true,dispose(){
    if(disposed)return;disposed=true;
    for(const [target,type,handler] of listeners)target.removeEventListener(type,handler,options);
    overlay.remove();lines.length=0;observers.delete(doc);
  }});
  observers.set(doc,instance);return instance;
}
