const OWNER_KEY='aster.pairing-owner.v1';
const COMMANDS=new Set(['up','down','select','back','details','undo']);
const RESULTS=new Set(['applied','stale','failed']);
const version=value=>Number.isSafeInteger(value)&&value>=0;
const connection=value=>['waiting','connected','offline'].includes(value)?value:'waiting';
const unavailable=()=>new Error('The pairing connection is unavailable. Try again.');
const REQUEST_MESSAGES={
  invalid_code:'Enter the six-digit code shown on the display.',
  code_unavailable:'This code expired or was already used. Get a new code from the display.',
  code_not_found:'This code was not found. Get a new code from the display.',
  code_expired:'This code expired. Get a new code from the display.',
  pairing_expired:'This code expired. Get a new code from the display.',
  already_claimed:'This code was already used. Get a new code from the display.',
  code_already_claimed:'This code was already used. Get a new code from the display.',
  too_many_attempts:'Too many pairing attempts. Wait a minute and try again.',
  device_limit:'Disconnect a display before connecting another one.'
};

class PairingRequestError extends Error {
  constructor(status,code=''){
    const known=typeof code==='string'&&Object.hasOwn(REQUEST_MESSAGES,code);
    super(status===403?'Local connection permission changed. Refresh the companion page.':known?REQUEST_MESSAGES[code]:unavailable().message);
    this.status=status;this.code=code==='stale_display'||known?code:'';
  }
}

// Only the display projection crosses the bridge. Action snapshots, IDs,
// captured context, clips, and credential fields are deliberately not copied.
function displayProjection(value){
  if(!value||typeof value!=='object'||Array.isArray(value))throw new Error('The display is not ready to connect.');
  const display={};
  for(const key of ['kind','label','title','copy','detail','status','source','selectLabel','panelId','detailsLabel','undoLabel'])
    if(typeof value[key]==='string')display[key]=value[key];
  if(typeof value.attention==='string'&&value.attention.length<=16)display.attention=value.attention;
  for(const key of ['page','total','selectedIndex'])if(version(value[key]))display[key]=value[key];
  for(const key of ['selectDisabled','previousDisabled','nextDisabled','notice','panelOpen','detailsAvailable','undoAvailable'])
    if(typeof value[key]==='boolean')display[key]=value[key];
  if(Array.isArray(value.choices))display.choices=value.choices.filter(choice=>choice&&typeof choice==='object')
    .map(choice=>({label:typeof choice.label==='string'?choice.label:'',
      ...(typeof choice.description==='string'?{description:choice.description}:{}),disabled:Boolean(choice.disabled)}));
  return display;
}

/** An explicitly started, account-free bridge for the current glasses display. */
export class PairingClient {
  #getDisplay;#onCommand;#onStatus;#getToken;#storage;#fetch;#setTimeout;#clearTimeout;#crypto;
  #pollMs;#retryMs;#owner=null;#active=false;#generation=0;#timer=null;#controller=null;
  #busy=false;#operation=null;#startPromise=null;#publishPending=false;#lastPublished=null;
  #version=0;#seen=new Set();#state={active:false,phase:'idle',connection:'offline',version:0};

  constructor({getDisplay,onCommand,onStatus=()=>{},getToken,storage,fetchImpl=(...args)=>globalThis.fetch(...args),
    setTimeoutImpl=(...args)=>globalThis.setTimeout(...args),clearTimeoutImpl=(...args)=>globalThis.clearTimeout(...args),
    cryptoImpl=globalThis.crypto,pollMs=100,retryMs=1000}={}){
    if(typeof getDisplay!=='function'||typeof onCommand!=='function'||typeof getToken!=='function')
      throw new TypeError('Pairing needs display, command, and local authorization callbacks.');
    this.#getDisplay=getDisplay;this.#onCommand=onCommand;this.#onStatus=onStatus;this.#getToken=getToken;
    this.#storage=storage;this.#fetch=fetchImpl;this.#setTimeout=setTimeoutImpl;this.#clearTimeout=clearTimeoutImpl;
    this.#crypto=cryptoImpl;this.#pollMs=Number.isFinite(pollMs)&&pollMs>=0?pollMs:100;
    this.#retryMs=Number.isFinite(retryMs)?Math.max(1000,retryMs):1000;
  }

  get active(){return this.#active;}
  get state(){return {...this.#state};}

  #status(update){
    const next={...this.#state,...update,active:this.#active,version:this.#version};
    if(!Object.hasOwn(update,'error'))delete next.error;
    if(JSON.stringify(next)===JSON.stringify(this.#state))return;
    this.#state=next;
    try{this.#onStatus({...next})?.catch?.(()=>{});}catch{} // Rendering cannot break the serialized bridge.
  }

  #ownerCredential(){
    if(this.#owner)return this.#owner;
    try{
      const storage=this.#storage??globalThis.localStorage;
      let owner=storage.getItem(OWNER_KEY);
      if(typeof owner!=='string'||!/^[a-f0-9]{64}$/.test(owner)){
        const bytes=new Uint8Array(32);this.#crypto.getRandomValues(bytes);
        owner=Array.from(bytes,byte=>byte.toString(16).padStart(2,'0')).join('');
        storage.setItem(OWNER_KEY,owner);
      }
      this.#owner=owner;return owner;
    }catch{throw new Error('This browser cannot save a pairing connection.');}
  }

  #display(){return displayProjection(this.#getDisplay());}
  #sameDisplay(display){return this.#lastPublished!==null&&JSON.stringify(display)===JSON.stringify(this.#lastPublished);}
  #current(generation){return this.#active&&generation===this.#generation;}

  async #request(path,body,signal=this.#controller?.signal){
    const owner=this.#ownerCredential();
    let token;try{token=this.#getToken();}catch{throw unavailable();}
    if(typeof token!=='string'||!token)throw new PairingRequestError(403);
    try{
      const response=await this.#fetch(path,{method:body===undefined?'GET':'POST',cache:'no-store',credentials:'same-origin',
        headers:{'X-Aster-Token':token,'X-Aster-Owner':owner,...(body===undefined?{}:{'Content-Type':'application/json'})},
        ...(body===undefined?{}:{body:JSON.stringify(body)}),signal});
      if(!response.ok){
        let code='';try{const data=await response.json();code=data?.code??data?.error?.code??(typeof data?.error==='string'?data.error:'');}catch{}
        throw new PairingRequestError(response.status,code);
      }
      const result=await response.json();
      if(!result||typeof result!=='object')throw unavailable();
      return result;
    }catch(error){throw error instanceof PairingRequestError?error:unavailable();} // Never forward response text or request credentials to UI callbacks.
  }

  async #publishRequest(path,body,generation){
    try{return {result:await this.#request(path,body),display:body.display};}
    catch(error){
      if(error.status!==409||error.code!=='stale_display'||!this.#current(generation))throw error;
      // A command may have expired, or an acknowledgement may have been lost.
      // Re-register the present screen to resynchronise; never replay the command.
      const display=this.#display(),result=await this.#request('/api/pair/owner',{display});
      return {result,display};
    }
  }

  #acceptPublished(result,display){
    if(!version(result.version))throw unavailable();
    this.#version=result.version;this.#lastPublished=display;
    const connected=connection(result.connection??this.#state.connection);
    this.#status({phase:connected,connection:connected});
  }

  #schedule(delay){
    if(!this.#active)return;
    if(this.#timer!==null)this.#clearTimeout(this.#timer);
    const generation=this.#generation;
    this.#timer=this.#setTimeout(()=>{this.#timer=null;return this.#poll(generation);},delay);
  }

  #finish(generation,retry=false){
    if(!this.#current(generation))return;
    this.#busy=false;this.#operation=null;
    let changed=false;try{changed=this.#publishPending&&!this.#sameDisplay(this.#display());}catch{}
    this.#publishPending=false;
    this.#schedule(retry?this.#retryMs:changed?0:this.#pollMs);
  }

  async start(){
    if(this.#active)return this.#startPromise??this.state;
    this.#active=true;this.#busy=true;this.#version=0;this.#lastPublished=null;
    this.#publishPending=false;this.#controller=new AbortController();
    const generation=++this.#generation;this.#status({phase:'starting',connection:'waiting'});
    const task=(async()=>{
      try{
        const display=this.#display(),result=await this.#request('/api/pair/owner',{display});
        if(!this.#current(generation))return this.state;
        this.#acceptPublished(result,display);return this.state;
      }catch(error){
        if(!this.#current(generation))return this.state;
        const safeError=error instanceof PairingRequestError?error:unavailable();
        if(this.#current(generation)){
          this.#active=false;this.#busy=false;this.#status({phase:'offline',connection:'offline',error:safeError.message});
        }
        throw safeError;
      }finally{
        if(generation===this.#generation)this.#startPromise=null;
        this.#finish(generation);
      }
    })();
    this.#startPromise=task;this.#operation=task;return task;
  }

  async claim(code,{assistant=false}={}){
    if(typeof code!=='string'||!code.trim())throw new Error('Enter the code shown on the display.');
    if(typeof assistant!=='boolean')throw new Error('Choose a valid glasses connection.');
    await this.start();
    const generation=this.#generation;
    while(this.#current(generation)&&this.#busy)await this.#operation;
    if(!this.#current(generation))return this.state;
    if(this.#timer!==null){this.#clearTimeout(this.#timer);this.#timer=null;}
    this.#busy=true;
    const task=(async()=>{
      let retry=false;
      try{
        const result=await this.#request('/api/pair/claim',{code:code.trim(),...(assistant?{assistant:true}:{})});
        if(!this.#current(generation))return this.state;
        if(version(result.version))this.#version=result.version;
        const connected=connection(result.connection??this.#state.connection);
        this.#status({phase:connected,connection:connected});return this.state;
      }catch(error){
        if(!this.#current(generation))return this.state;
        retry=true;
        if(error.status===403){this.#active=false;this.#busy=false;}
        this.#status({phase:'offline',connection:'offline',error:error.message});
        throw error;
      }finally{this.#finish(generation,retry);}
    })();
    this.#operation=task;return task;
  }

  publishSoon(){
    if(!this.#active)return false;
    try{if(this.#sameDisplay(this.#display()))return false;}catch{return false;}
    if(this.#busy){this.#publishPending=true;return true;}
    this.#schedule(0);return true;
  }

  async #poll(generation){
    if(!this.#current(generation))return;
    if(this.#busy){this.#publishPending=true;return;}
    this.#busy=true;
    const task=(async()=>{
      let retry=false;
      try{
        const display=this.#display(),published=await this.#publishRequest('/api/pair/publish',{display,version:this.#version},generation);
        if(!this.#current(generation))return;
        this.#acceptPublished(published.result,published.display);
        const response=await this.#request('/api/pair/commands?wait=1');
        if(!this.#current(generation))return;
        const command=Array.isArray(response.commands)?response.commands[0]:null;
        if(!command)return;
        const id=command.commandId??command.id,expected=command.expectedVersion??command.version;
        if(typeof id!=='string'||!id||id.length>200||this.#seen.has(id))return;
        this.#seen.add(id); // Delivery is consumed before any await; failed acknowledgements never replay it.
        let result='stale';
        if(!COMMANDS.has(command.command))result='failed';
        else if(expected===this.#version&&this.#sameDisplay(this.#display())){
          try{
            const outcome=await this.#onCommand(command.command);
            result=RESULTS.has(outcome)?outcome:outcome===false?'stale':'applied';
          }catch{result='failed';}
        }
        if(!this.#current(generation))return;
        const updated=this.#display(),ack=await this.#publishRequest('/api/pair/ack',
          {commandId:id,display:updated,result,version:this.#version},generation);
        if(!this.#current(generation))return;
        this.#acceptPublished(ack.result,ack.display);
      }catch(error){
        retry=true;
        if(this.#current(generation)){
          if(error.status===403){this.#active=false;this.#busy=false;}
          this.#status({phase:'offline',connection:'offline',error:error instanceof PairingRequestError?error.message:unavailable().message});
        }
      }finally{this.#finish(generation,retry);}
    })();
    this.#operation=task;return task;
  }

  stop(){
    this.#active=false;this.#generation++;
    if(this.#timer!==null)this.#clearTimeout(this.#timer);
    this.#timer=null;this.#controller?.abort();this.#controller=null;
    this.#busy=false;this.#operation=null;this.#startPromise=null;this.#publishPending=false;
    this.#status({phase:'idle',connection:'offline'});
  }

  async revoke(){
    const hadOwner=Boolean(this.#owner);
    this.stop();
    if(!hadOwner)return false;
    await this.#request('/api/pair/revoke',{},undefined);
    return true;
  }
}
