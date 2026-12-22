const SESSION_KEY='aster.companion-session.v1';
const OWNER_KEY='aster.pairing-owner.v1';
const validOwner=value=>typeof value==='string'&&/^[a-f0-9]{64}$/.test(value);
const validToken=value=>typeof value==='string'&&value.length>=32&&value.length<=2048&&/^[A-Za-z0-9_.-]+$/.test(value);
const STREAM_ENDPOINT='https://aster-api-000000000000.europe-west2.run.app/api/ask/stream';

// This public build setting can bypass Hosting's response buffering for one
// authenticated stream. It never chooses a destination for access or pairing.
export function hostedStreamEndpoint(value){return value===STREAM_ENDPOINT?STREAM_ENDPOINT:null;}

/** Private companion access, separate from the wearer's short pairing code. */
export class CompanionAccess {
  #session;#local;#crypto;#fetch;#token=null;#onExpired;#generation=0;
  constructor({sessionStorage,localStorage,cryptoImpl=globalThis.crypto,
    fetchImpl=(...args)=>globalThis.fetch(...args),onExpired=()=>{}}={}){
    this.#session=sessionStorage;this.#local=localStorage;this.#crypto=cryptoImpl;this.#fetch=fetchImpl;this.#onExpired=onExpired;
    try{const token=(this.#session??globalThis.sessionStorage).getItem(SESSION_KEY);if(validToken(token))this.#token=token;}catch{}
  }
  get token(){return this.#token;}
  owner(){
    try{
      const storage=this.#local??globalThis.localStorage;let owner=storage.getItem(OWNER_KEY);
      if(!validOwner(owner)){
        const bytes=new Uint8Array(32);this.#crypto.getRandomValues(bytes);
        owner=Array.from(bytes,value=>value.toString(16).padStart(2,'0')).join('');storage.setItem(OWNER_KEY,owner);
      }
      return owner;
    }catch{throw new Error('This browser cannot keep a private companion connection. Use a regular browser window.');}
  }
  headers(token=this.#token){return token?{'X-Aster-Token':token,'X-Aster-Owner':this.owner()}:{};}
  clear(){this.#generation++;this.#token=null;try{(this.#session??globalThis.sessionStorage).removeItem(SESSION_KEY);}catch{}}
  async unlock(code){
    if(typeof code!=='string'||!code.trim()||code.length>256)throw new Error('Enter your private access code.');
    const generation=++this.#generation;
    const response=await this.#fetch('/api/auth/session',{method:'POST',cache:'no-store',credentials:'same-origin',
      headers:{'Content-Type':'application/json'},body:JSON.stringify({code:code.trim(),owner:this.owner()})});
    let data;try{data=await response.json();}catch{}
    if(!response.ok)throw new Error(response.status===429?'Too many attempts. Wait a minute, then try again.':response.status===401?'That access code was not accepted. Check it and try again.':'The private connection is unavailable. Try again.');
    if(!validToken(data?.token))throw new Error('The private connection returned an invalid session. Try again.');
    if(generation!==this.#generation)throw new Error('This connection attempt was cancelled. Enter the access code again.');
    // A blocked session store can still work for this open page; never fall back
    // to a URL, localStorage, exported memories, or a persistent provider key.
    this.#token=data.token;
    try{(this.#session??globalThis.sessionStorage).setItem(SESSION_KEY,data.token);}catch{}
    return {token:data.token,expiresIn:data.expiresIn};
  }
  async request(path,options={}){
    const generation=this.#generation,headers={...options.headers,...this.headers()},sentToken=headers['X-Aster-Token'];
    const response=await this.#fetch(path,{credentials:'same-origin',...options,headers});
    if(response.status===401&&sentToken&&sentToken===this.#token&&generation===this.#generation){this.clear();this.#onExpired();}
    return response;
  }
}
