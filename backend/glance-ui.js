import {escapeHTML as e} from './core.js';

const string=value=>typeof value==='string'?value:'';
const integer=(value,fallback=0)=>Number.isFinite(value)?Math.floor(value):fallback;
const off=value=>value?'disabled aria-disabled="true"':'';
const clamp=(value,min,max)=>Math.min(max,Math.max(min,value));

/** A passive reading card or a small focused menu. Actions are handled by the app. */
export function glanceHTML({label='',title='',copy='',detail='',status='',source='',page=0,total=1,
  choices=[],selectedIndex=0,selectLabel='Actions',selectDisabled=false,
  previousDisabled=false,nextDisabled=false,notice=false,detailsAvailable=false,undoAvailable=false}={}){
  const items=Array.isArray(choices)?choices.filter(item=>item&&typeof item==='object'):[];
  const count=Math.max(1,integer(total,1)),card=clamp(integer(page),0,count-1);
  const index=clamp(integer(selectedIndex),0,Math.max(0,items.length-1));
  const first=clamp(index-1,0,Math.max(0,items.length-3));
  const visible=items.slice(first,first+3),selected=items[index];
  const blocked=Boolean(selectDisabled||selected?.disabled);
  const command=string(selectLabel)||'Actions';
  const position=items.length?`${index+1} / ${items.length}`:`${card+1} / ${count}`;
  return `<div class="device glance-device${items.length?' glance-menu':''}${notice?' glance-notice':''}" aria-label="Glasses preview. Focus a control and press Enter to pinch."><div class="device-top"><span class="device-logo">aster</span>${string(status)?`<span class="device-status">${e(status)}</span>`:''}</div><div class="device-middle">${string(label)?`<div class="device-eyebrow">${e(label)}</div>`:''}${string(title)?`<h3 class="device-title">${e(title)}</h3>`:''}${string(copy)?`<p class="device-copy"${notice?' role="status"':''}>${e(copy)}</p>`:''}${visible.length?`<div class="device-choices glance-choices" role="group" aria-label="Actions">${visible.map((item,offset)=>{
    const itemIndex=first+offset,active=itemIndex===index;
    return `<div class="device-choice glance-choice${active?' selected':''}" data-index="${itemIndex}" ${active?'aria-current="true"':''}><span class="glance-choice-cursor" aria-hidden="true">${active?'›':''}</span><span class="glance-choice-text"><strong>${e(string(item.label))}</strong>${string(item.description)?`<small>${e(item.description)}</small>`:''}</span></div>`;
  }).join('')}</div>`:''}${string(detail)?`<p class="glance-detail">${e(detail)}</p>`:''}${string(source)?`<p class="glance-source">${e(source)}</p>`:''}</div><div class="device-bottom"><span class="glance-position" aria-label="${items.length?'Option':'Card'} ${position.replace(' / ',' of ')}">${position}</span>${blocked?'':`<button type="button" class="glance-pinch" data-action="hud-select">Pinch · ${e(command)}</button>`}</div></div>`;
}

/** The companion controls mirror the command currently visible in the display. */
export function bandControlsHTML({selectLabel='Actions',selectDisabled=false,
  previousDisabled=false,nextDisabled=false,context='Cards',detailsAvailable=false,undoAvailable=false}={}){
  const command=string(selectLabel)||'Actions',scope=string(context)||'Cards';
  return `<div class="band-controls glance-band" role="group" aria-label="Band preview controls"><span class="glance-band-context">${e(scope)}</span><div>${previousDisabled?'':'<button type="button" data-action="hud-up" aria-label="Previous">Previous</button>'}${detailsAvailable?'<button type="button" data-action="hud-details">Details</button>':''}${undoAvailable?'<button type="button" data-action="hud-undo">Undo</button>':''}${nextDisabled?'':'<button type="button" data-action="hud-down" aria-label="Next">Next</button>'}<button type="button" class="band-back" data-action="hud-back" aria-label="Back">Back</button></div></div>`;
}
