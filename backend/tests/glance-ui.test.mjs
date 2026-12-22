import test from 'node:test';
import assert from 'node:assert/strict';
import {glanceHTML,bandControlsHTML} from '../glance-ui.js';

const button=(html,action)=>html.match(new RegExp(`<button[^>]*data-action="${action}"[^>]*>`))?.[0]||'';
const indices=html=>[...html.matchAll(/<div class="device-choice glance-choice(?: selected)?" data-index="(\d+)"/g)].map(match=>Number(match[1]));

test('reading cards have an explicit pinch action and no implicit save or external writes',()=>{
  const html=glanceHTML({label:'Reviewed question',copy:'Who will investigate offline use?',selectLabel:'Actions'});
  assert.match(html,/class="device glance-device" aria-label=/);
  assert.doesNotMatch(html,/tabindex=/);
  assert.match(html,/Focus a control and press Enter to pinch/);
  assert.match(html,/Pinch · Actions/);
  assert.doesNotMatch(html,/onclick|data-action="(?:save|research|resolve|send)/);
  assert.doesNotMatch(button(html,'hud-select'),/disabled/);
  assert.match(html,/aria-label="Card 1 of 1"/);
});

test('all optional display text and menu fields escape markup',()=>{
  const html=glanceHTML({label:'<b>Label</b>',title:'<script>Title</script>',copy:'<img src=x> & copy',
    detail:'<b>Owner</b> & due',status:'"Status"',source:'<a href=x>Source</a>',selectLabel:'<svg>select</svg>',
    choices:[{label:'<em>Choice</em>',description:'<iframe>description</iframe>'}]});
  for(const token of ['&lt;b&gt;Label&lt;/b&gt;','&lt;script&gt;Title&lt;/script&gt;','&lt;img src=x&gt; &amp; copy',
    '&lt;b&gt;Owner&lt;/b&gt; &amp; due','&quot;Status&quot;','&lt;a href=x&gt;Source&lt;/a&gt;','&lt;svg&gt;select&lt;/svg&gt;','&lt;em&gt;Choice&lt;/em&gt;',
    '&lt;iframe&gt;description&lt;/iframe&gt;'])assert.ok(html.includes(token),token);
  assert.doesNotMatch(html,/<script|<img|<iframe|<svg|<em>|<a /);
});

test('reading preserves all supplied factual copy, including newlines',()=>{
  const copy='A specific claim with its qualifier.\n'+'Evidence must remain available. '.repeat(30)+'Final qualification.';
  const html=glanceHTML({copy});
  assert.ok(html.includes(copy));
  assert.doesNotMatch(html,/…/);
});

test('reviewed metadata is visible beside the reading copy with its exact literal wording',()=>{
  const detail='Owner: Jordan and Maya\nDue: Next Thursday';
  const html=glanceHTML({copy:'Sketch the controls.',detail});
  assert.ok(html.includes(`<p class="glance-detail">${detail}</p>`));
  assert.ok(html.indexOf('Sketch the controls.')<html.indexOf('Owner: Jordan'));
  assert.doesNotMatch(html,/onclick|data-action="(?:complete|send)/);
  for(const value of ['',null,{},42])assert.doesNotMatch(glanceHTML({detail:value}),/class="glance-detail"/);
});

test('a three-choice menu renders passive rows with one selected option and one pinch target',()=>{
  const html=glanceHTML({choices:[{label:'Research'},{label:'Attach answer'},{label:'Resolve question'}],selectedIndex:1,selectLabel:'Attach answer'});
  assert.deepEqual(indices(html),[0,1,2]);
  assert.equal([...html.matchAll(/class="device-choice glance-choice selected"/g)].length,1);
  assert.match(html,/<div class="device-choice glance-choice selected" data-index="1" aria-current="true"/);
  assert.doesNotMatch(html,/data-action="hud-choice"|tabindex=|aria-pressed=/);
  assert.equal([...html.matchAll(/<button\b/g)].length,1);
  assert.match(html,/aria-label="Option 2 of 3"/);
  assert.match(html,/Pinch · Attach answer/);
});

test('long menus expose at most three nearby choices and retain original indices',()=>{
  const choices=Array.from({length:8},(_,index)=>({label:`Option ${index}`}));
  for(const [selectedIndex,expected] of [[0,[0,1,2]],[3,[2,3,4]],[7,[5,6,7]]]){
    const html=glanceHTML({choices,selectedIndex});
    assert.deepEqual(indices(html),expected);
    assert.match(html,new RegExp(`aria-label="Option ${selectedIndex+1} of 8"`));
    assert.match(html,new RegExp(`<div class="device-choice glance-choice selected" data-index="${selectedIndex}"`));
  }
});

test('indices and card counters clamp safely without leaking invalid values',()=>{
  const choices=[{label:'First'},{label:'Last'}];
  assert.match(glanceHTML({page:-10,total:2}),/Card 1 of 2/);
  assert.match(glanceHTML({page:90,total:2}),/Card 2 of 2/);
  assert.match(glanceHTML({page:NaN,total:Infinity}),/Card 1 of 1/);
  assert.match(glanceHTML({page:3.9,total:5.9}),/Card 4 of 5/);
  assert.match(glanceHTML({choices,selectedIndex:-4}),/selected" data-index="0"/);
  assert.match(glanceHTML({choices,selectedIndex:500}),/selected" data-index="1"/);
  assert.match(glanceHTML({choices:null,status:null,copy:{bad:true},title:42}),/Card 1 of 1/);
  assert.doesNotMatch(glanceHTML({choices:null,status:null,copy:{bad:true},title:42}),/undefined|\[object Object\]|NaN/);
});

test('unavailable selected choices and pending actions omit the pinch focus stop',()=>{
  const choices=[{label:'Available'},{label:'Unavailable',disabled:true}];
  const blocked=glanceHTML({choices,selectedIndex:1,selectLabel:'Unavailable'});
  assert.equal(button(blocked,'hud-select'),'');
  assert.match(blocked,/data-index="1" aria-current="true"/);
  assert.doesNotMatch(blocked,/<button\b|tabindex=/);
  assert.ok(button(glanceHTML({choices,selectedIndex:0}),'hud-select'));
  assert.equal(button(glanceHTML({selectDisabled:true}),'hud-select'),'');
});

test('notice cards add an accessible status without live announcing every reading card',()=>{
  assert.match(glanceHTML({copy:'Saved locally.',notice:true}),/glance-notice/);
  assert.match(glanceHTML({copy:'Saved locally.',notice:true}),/class="device-copy" role="status"/);
  assert.doesNotMatch(glanceHTML({copy:'Reading a question.'}),/role="status"/);
});

test('band controls expose navigation while the card owns the single primary pinch target',()=>{
  const html=bandControlsHTML({selectLabel:'Open actions',context:'Question cards'});
  for(const action of ['hud-up','hud-down','hud-back'])assert.ok(button(html,action),action);
  assert.match(html,/>Previous<\/button>/);assert.match(html,/>Next<\/button>/);assert.match(html,/>Back<\/button>/);
  assert.equal(button(html,'hud-select'),'');
  assert.equal([...`${glanceHTML({selectLabel:'Open actions'})}${html}`.matchAll(/data-action="hud-select"/g)].length,1);
  assert.match(html,/class="glance-band-context">Question cards<\/span>/);
  assert.doesNotMatch(html,/onclick|data-action="save/);
});

test('band bounds hide unavailable commands and expose Details and Undo only when available',()=>{
  const html=bandControlsHTML({selectDisabled:true,previousDisabled:true,nextDisabled:false});
  assert.equal(button(html,'hud-up'),'');
  assert.equal(button(html,'hud-select'),'');
  assert.doesNotMatch(button(html,'hud-down'),/disabled/);
  assert.doesNotMatch(button(html,'hud-back'),/disabled/);
  assert.equal(button(bandControlsHTML({nextDisabled:true}),'hud-down'),'');
  for(const action of ['hud-details','hud-undo']){
    assert.equal(button(html,action),'');
    assert.ok(button(bandControlsHTML({detailsAvailable:true,undoAvailable:true}),action));
  }
  const allControls=glanceHTML()+bandControlsHTML({detailsAvailable:true,undoAvailable:true});
  assert.equal([...allControls.matchAll(/<button\b/g)].length,6);
  assert.doesNotMatch(allControls,/tabindex=|disabled/);
});

test('band labels escape injected text and have sensible missing-value defaults',()=>{
  const html=bandControlsHTML({selectLabel:'"<b>Execute</b>',context:'<script>Cards</script>'});
  assert.match(html,/&lt;script&gt;Cards&lt;\/script&gt;/);
  assert.doesNotMatch(html,/<script|<b>/);
  assert.match(glanceHTML({selectLabel:null}),/Pinch · Actions/);
  assert.match(bandControlsHTML({selectLabel:null,context:{}}),/>Cards<\/span>/);
});
