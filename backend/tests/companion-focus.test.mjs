import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
import {webcrypto} from 'node:crypto';

const modules=await Promise.all(['core','research-core','live-context','memory-core','meeting-brief-core',
  'meeting-brief-ui','brief-research-core','brief-research-ui','glance-ui','next-steps-core','tools','icons']
  .map(name=>import(`../${name}.js`)));
const globals=Object.assign({},...modules);
const appSource=readFileSync(new URL('../app.js',import.meta.url),'utf8')
  .replace(/^import .*$/gm,'').replace(/^init\(\)\.catch\(failure\);$/m,'');
const note=id=>({id,title:`Note ${id}`,text:`Original ${id}`,memoryType:'note',enabled:true,memoryVersion:1,
  createdAt:'2026-09-30T09:00:00Z'});

// Model the relevant browser lifecycle: replacing root.innerHTML detaches its
// controls and drops focus; modal close dispatches its native close event later.
function fixture(){
  const documentListeners=new Map(),dialogListeners=new Map(),writes=[],pendingClose=[];
  const document={body:{tagName:'BODY',closest:()=>null},activeElement:null,querySelectorAll:()=>[],
    addEventListener(type,handler){documentListeners.set(type,handler);}};
  document.activeElement=document.body;
  let rootNodes=[],dialogNodes=[];
  const node=(scope,{id='',dataset={},tagName='BUTTON',disabled=false,hidden=false}={})=>({id,dataset,tagName,disabled,hidden,isConnected:true,
    focus(){if(!this.isConnected||this.disabled||this.hidden||scope==='root'&&dialog.open)return;document.activeElement=this;},
    closest(selector){return selector==='[hidden]'&&this.hidden?this:null;},
    setSelectionRange(start,end){this.selectionStart=start;this.selectionEnd=end;}});
  function query(nodes,selector){
    if(selector.includes(','))return selector.split(',').map(value=>query(nodes,value)).find(Boolean)||null;
    const action=selector.match(/data-action="([^"]+)"/)?.[1];
    return nodes.find(value=>(!selector.includes(':not(:disabled)')||!value.disabled)&&
      (action?value.dataset.action===action:selector.startsWith('#')?value.id===selector.slice(1):
        selector.startsWith('input')?value.tagName==='INPUT':selector.startsWith('textarea')?value.tagName==='TEXTAREA':
          selector.startsWith('select')?value.tagName==='SELECT':selector.startsWith('button')?value.tagName==='BUTTON':false))||null;
  }
  const root={contains:value=>rootNodes.includes(value),querySelector:selector=>query(rootNodes,selector),querySelectorAll:()=>rootNodes,
    set innerHTML(value){
      this.html=value;
      if(rootNodes.includes(document.activeElement))document.activeElement=document.body;
      rootNodes.forEach(value=>{value.isConnected=false;});
      const records=vm.runInContext('memories',context);
      rootNodes=[node('root',{dataset:{action:'new-memory'}}),node('root',{id:'memory-search',tagName:'INPUT'}),...records.map(record=>node('root',{dataset:{action:'edit-memory',id:record.id}})),
        node('root',{dataset:{action:'workspace'}})];
    },get innerHTML(){return this.html||'';}};
  const dialog={open:false,className:'',querySelector:selector=>query(dialogNodes,selector),
    addEventListener(type,handler){dialogListeners.set(type,handler);},
    set innerHTML(value){this.html=value;dialogNodes.forEach(value=>{value.isConnected=false;});
      dialogNodes=[node('dialog',{tagName:'INPUT'}),node('dialog',{dataset:{action:'close-dialog'}})];},
    showModal(){this.open=true;dialogNodes[1]?.focus();},
    close(){this.open=false;document.activeElement=document.body;pendingClose.push(()=>dialogListeners.get('close')?.());}};
  const toast={textContent:'',className:'',classList:{add(){},remove(){}}};
  document.querySelector=selector=>selector==='#app'?root:selector==='#dialog'?dialog:selector==='#toast'?toast:null;
  document.getElementById=id=>rootNodes.find(value=>value.id===id)||null;
  const context=vm.createContext({...globals,e:globals.escapeHTML,document,window:{addEventListener(){}},crypto:webcrypto,
    structuredClone,performance,AbortController,DOMException,URL,Blob,setTimeout:()=>1,clearTimeout(){},setInterval:()=>1,
    FormData:class{constructor(form){this.values=form.values;}get(key){return this.values[key]??null;}has(key){return Object.hasOwn(this.values,key);}},
    storage:{async put(store,value){writes.push({store,value:structuredClone(value)});}},
    fetch(){throw new Error('Focus tests must not use HTTP.');}});
  vm.runInContext(appSource,context,{filename:'app.js'});
  const run=code=>vm.runInContext(code,context);
  context.testNotes=[note('first'),note('second')];run('view="memory";storageReady=true;memories=structuredClone(testNotes);render()');
  return {run,context,document,dialog,root,writes,
    editControl:id=>rootNodes.find(value=>value.dataset.action==='edit-memory'&&value.dataset.id===id),
    async save(){documentListeners.get('submit')({target:{id:'memory-form',dataset:{id:'second'},values:{title:'Edited second',text:'Saved second',kind:'note',enabled:'on'}},preventDefault(){}});
      for(let i=0;i<8;i++)await new Promise(resolve=>setImmediate(resolve));},
    nativeClose(){while(pendingClose.length)pendingClose.shift()();},
    cancel(){let prevented=false;dialogListeners.get('cancel')({preventDefault(){prevented=true;}});dialog.close();return prevented;}};
}

test('saving an editor restores its replaced companion trigger after render and the delayed native close event',async()=>{
  const f=fixture(),original=f.editControl('second');original.focus();f.run('showMemoryEditor("second")');
  assert.equal(f.document.activeElement.tagName,'INPUT');await f.save();
  const replacement=f.editControl('second');assert.notEqual(replacement,original);assert.equal(original.isConnected,false);
  assert.equal(f.document.activeElement,replacement);f.nativeClose();assert.equal(f.document.activeElement,replacement);
  assert.equal(f.dialog.open,false);assert.equal(f.writes.length,1);assert.equal(f.writes[0].value.text,'Saved second');
});

test('native dialog cancellation keeps default Back handling and restores the matching companion control',()=>{
  const f=fixture();f.editControl('second').focus();f.run('showMemoryEditor("second")');
  assert.equal(f.cancel(),false);f.nativeClose();
  assert.equal(f.document.activeElement,f.editControl('second'));assert.notEqual(f.document.activeElement,f.document.body);
});

test('a removed dialog trigger falls back to an enabled primary after close and rendering',()=>{
  const f=fixture();f.editControl('second').focus();f.run('showMemoryEditor("second");memories=memories.filter(record=>record.id!=="second");closeDialog();render()');
  f.nativeClose();assert.equal(f.editControl('second'),undefined);assert.equal(f.document.activeElement.dataset.action,'new-memory');
  assert.equal(f.document.activeElement.disabled,false);assert.ok(f.root.contains(f.document.activeElement));
});

test('root sync preserves an exact focused control while a modal sync keeps focus inside its editor',()=>{
  const f=fixture();f.editControl('second').focus();f.run('render()');assert.equal(f.document.activeElement,f.editControl('second'));
  f.run('showMemoryEditor("second")');const editor=f.document.activeElement;f.run('render()');
  assert.equal(f.document.activeElement,editor);assert.equal(editor.tagName,'INPUT');assert.equal(f.dialog.open,true);
});

test('a delayed native close event preserves deliberate focus set by the next companion action',()=>{
  const f=fixture();f.editControl('second').focus();f.run('showMemoryEditor("second");closeDialog();render()');
  const search=f.root.querySelector('#memory-search');search.focus();search.setSelectionRange(3,3);f.nativeClose();
  assert.equal(f.document.activeElement,search);assert.equal(search.selectionStart,3);assert.equal(search.selectionEnd,3);
});
