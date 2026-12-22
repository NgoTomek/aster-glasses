import test from 'node:test';
import assert from 'node:assert/strict';
import {initInputDebug} from '../input-debug.js';

function target(){
  const listeners=new Map(),registrations=[];
  return {listeners,registrations,addEventListener(type,handler,options){
    listeners.set(type,handler);registrations.push({type,handler,options});
  },removeEventListener(type,handler){assert.equal(listeners.get(type),handler);listeners.delete(type);},
  fire(type,event={}){listeners.get(type)?.(event);}};
}
function fixture(search='?debug=input'){
  const win={...target(),location:{search}},doc={...target(),visibilityState:'visible'},nodes=[];let ms=0;
  doc.body={appendChild(node){nodes.push(node);}};
  doc.createElement=tag=>({tagName:tag.toUpperCase(),attrs:{},style:{},textContent:'',
    setAttribute(key,value){this.attrs[key]=value;},remove(){nodes.splice(nodes.indexOf(this),1);}});
  return {win,doc,nodes,options:{window:win,document:doc,now:()=>ms},setTime(value){ms=value;},
    get text(){return nodes[0]?.textContent??'';}};
}

test('input debugging is entirely absent without the exact opt-in query',()=>{
  for(const search of ['', '?debug=other','?debug=Input','?debug=input-extra','?x=debug=input']){
    const f=fixture(search),debug=initInputDebug(f.options);
    assert.equal(debug.enabled,false);debug.dispose();assert.equal(f.nodes.length,0);
    assert.equal(f.doc.registrations.length,0);assert.equal(f.win.registrations.length,0);
  }
});

test('the opt-in overlay adds no focus stop and all observers are passive in the bubble phase',()=>{
  const f=fixture(),debug=initInputDebug(f.options);assert.equal(debug.enabled,true);assert.equal(f.nodes.length,1);
  const node=f.nodes[0];assert.equal(node.attrs['aria-hidden'],'true');assert.equal(node.attrs.tabindex,undefined);
  assert.match(node.style.cssText,/pointer-events:none/);assert.match(node.style.cssText,/max-width:min\(180px,32vw\)/);
  assert.equal(f.text,'Input debug');
  const registrations=[...f.doc.registrations,...f.win.registrations];
  assert.deepEqual(new Set(registrations.map(value=>value.type)),new Set(['keydown','click','focusin','popstate','visibilitychange']));
  for(const value of registrations)assert.deepEqual(value.options,{capture:false,passive:true});
});

test('input observations preserve default handling and record only safe event metadata',()=>{
  const f=fixture();initInputDebug(f.options);let prevented=0;
  const event={preventDefault(){prevented++;},stopPropagation(){prevented++;},stopImmediatePropagation(){prevented++;}};
  f.setTime(1250);f.doc.fire('keydown',{...event,key:'Enter'});f.doc.fire('click',{...event,detail:0,target:{textContent:'PRIVATE',value:'PRIVATE'}});
  f.doc.fire('focusin',{...event,target:{tagName:'BUTTON',textContent:'PRIVATE',id:'PRIVATE'}});
  f.win.fire('popstate',{...event,state:{token:'PRIVATE'}});f.doc.visibilityState='hidden';f.doc.fire('visibilitychange',event);
  assert.equal(prevented,0);assert.match(f.text,/1\.3 key Enter/);assert.match(f.text,/click detail=0/);
  assert.match(f.text,/focus button/);assert.match(f.text,/popstate/);assert.match(f.text,/visibility hidden/);
  assert.doesNotMatch(f.text,/PRIVATE|token|value|textContent/);
});

test('typed keys, arbitrary targets, and unknown event values never become debug text',()=>{
  const f=fixture('?debug=input&unrelated=PRIVATE');initInputDebug({...f.options,maxEvents:6});
  f.doc.fire('keydown',{key:'PRIVATE'});f.doc.fire('keydown',{key:'p'});f.doc.fire('click',{detail:'PRIVATE'});
  f.doc.fire('focusin',{target:{tagName:'PRIVATE',value:'PRIVATE'}});f.doc.visibilityState='PRIVATE';f.doc.fire('visibilitychange');
  assert.equal(f.text.split('\n').filter(line=>/key other/.test(line)).length,2);
  assert.match(f.text,/click detail=\?/);assert.match(f.text,/focus element/);assert.match(f.text,/visibility other/);
  assert.doesNotMatch(f.text,/PRIVATE/);
});

test('only the last few events remain and opt-in initialization never installs duplicate observers',()=>{
  const f=fixture(),first=initInputDebug({...f.options,maxEvents:3}),again=initInputDebug(f.options);
  assert.equal(first,again);assert.equal(f.nodes.length,1);assert.equal(f.doc.registrations.length,4);
  for(let detail=0;detail<8;detail++)f.doc.fire('click',{detail});
  assert.equal(f.text.split('\n').length,4);assert.doesNotMatch(f.text,/detail=[0-4]/);assert.match(f.text,/detail=5/);
  assert.match(f.text,/detail=6/);assert.match(f.text,/detail=7/);
});

test('disposing removes all transient UI and listeners without saving or restoring input state',()=>{
  const f=fixture(),debug=initInputDebug(f.options);f.doc.fire('keydown',{key:'Enter'});debug.dispose();debug.dispose();
  assert.equal(f.nodes.length,0);assert.equal(f.doc.listeners.size,0);assert.equal(f.win.listeners.size,0);
  const second=initInputDebug(f.options);assert.notEqual(debug,second);assert.equal(f.text,'Input debug');second.dispose();
});

test('missing DOM surfaces and invalid debug event limits stay harmless',()=>{
  assert.equal(initInputDebug({window:undefined,document:undefined}).enabled,false);
  for(const maxEvents of [0,100,NaN]){
    const f=fixture();initInputDebug({...f.options,maxEvents});for(let detail=0;detail<20;detail++)f.doc.fire('click',{detail});
    assert.ok(f.text.split('\n').length<=7);
  }
});
