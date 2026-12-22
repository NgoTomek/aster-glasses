import test from 'node:test';
import assert from 'node:assert/strict';
import {followThroughHTML} from '../meeting-brief-ui.js';
import {briefResearchComposerHTML,briefResearchResultHTML} from '../brief-research-ui.js';

const origin={memoryId:'brief-1',itemId:'question-1',text:'How does offline retrieval work?',
  evidence:'We have not chosen an offline approach.',sourceTitle:'Prototype discussion'};
const question=(id,text,status=null,extra={})=>({id,kind:'question',text,status,evidence:origin.evidence,...extra});
const action=(id,text,status)=>({id,kind:'action',text,status,owner:null,due:null,evidence:'Alex will send notes.'});
const brief=items=>({id:'brief-1',kind:'meeting-brief',sourceTitle:'Prototype discussion',createdAt:'2026-09-30T10:00:00Z',
  brief:{reviewed:true,items}});
const render=(records,filter='all',extra={})=>followThroughHTML({workspace:{},records,filter,ready:true,...extra});
const button=(html,action)=>html.match(new RegExp(`<button[^>]*data-action="${action}"[^>]*>`))?.[0]||'';
const checkbox=html=>html.match(/<input[^>]*id="research-use-brief-context"[^>]*>/)?.[0]||'';

test('question resolution filters preserve legacy open questions and done actions',()=>{
  const record=brief([question('q1','Legacy open question'),question('q2','Reviewed resolved question','resolved',{resolvedAt:'2026-09-30T10:00:00Z'}),
    action('a1','Open action','open'),action('a2','Completed action','done')]);
  const open=render([record],'open');
  assert.match(open,/<h3>Legacy open question<\/h3>/);assert.match(open,/<h3>Open action<\/h3>/);
  assert.doesNotMatch(open,/<h3>Reviewed resolved question<\/h3>|<h3>Completed action<\/h3>/);
  const complete=render([record],'complete');
  assert.match(complete,/<h3>Reviewed resolved question<\/h3>/);assert.match(complete,/<h3>Completed action<\/h3>/);
  assert.doesNotMatch(complete,/<h3>Legacy open question<\/h3>|<h3>Open action<\/h3>/);
  assert.match(complete,/Resolved by you · 30 Sep/);assert.match(complete,/Reopen question/);
  const all=render([record]);
  for(const item of record.brief.items)assert.match(all,new RegExp(`<h3>${item.text}<\/h3>`));
  assert.match(all,/<strong>1<\/strong><span>Unresolved questions<\/span>/);
  assert.match(all,/1 resolved by you/);
});

test('saved questions expose explicit research, resolution and glasses source identities',()=>{
  const html=render([brief([question('q1','Investigate offline notes')])]);
  for(const action of ['research-brief-question','toggle-brief-question','preview-brief-question']){
    assert.match(button(html,action),/data-memory-id="brief-1"/);
    assert.match(button(html,action),/data-item-id="q1"/);
  }
  assert.match(html,/Research this point/);assert.match(html,/Resolve question/);assert.match(html,/View in glasses/);
  assert.match(html,/Research never resolves a question automatically/);
});

test('pending writes disable research and resolution but leave glasses preview available',()=>{
  const html=render([brief([question('q1','Investigate offline notes')])],'all',{pendingIds:new Set(['brief-1:q1'])});
  assert.match(button(html,'research-brief-question'),/disabled/);
  assert.match(button(html,'toggle-brief-question'),/disabled/);
  assert.doesNotMatch(button(html,'preview-brief-question'),/disabled/);
});

test('linked answers show bounded safe snippets, valid source count and freshness',()=>{
  const record=brief([question('q1','Question',null,{researchLinks:[{researchId:'r1'},{researchId:'r2'}]})]);
  const research={id:'r1',kind:'research',title:'A <script>source</script>',text:'<img src=x onerror=alert(1)> **Finding** [Bad](javascript:alert(1)) [Good](https://example.com/source)',
    sources:[{url:'https://example.com/source'},{url:'https://example.com/source'},{url:'javascript:alert(1)'},{url:'https://name:pass@example.com/'}]};
  const historical={...research,id:'r2',title:'Earlier answer',text:'An older retained answer.'};
  const html=render([record,research,historical],'all',{recordState:item=>({sourceCurrent:item.id!=='r2',memoryStatus:'enabled'})});
  assert.match(html,/Current saved answer/);assert.match(html,/Historical saved answer/);assert.match(html,/1 source/);
  assert.match(html,/&lt;script&gt;source&lt;\/script&gt;/);assert.match(html,/&lt;img src=x onerror=alert\(1\)&gt;/);
  assert.doesNotMatch(html,/<script|<img|href="javascript:|href="https:\/\/name:pass/);
  assert.match(html,/href="https:\/\/example.com\/source"/);
  assert.match(button(html,'open-brief-research'),/data-id="r1"/);
});

test('missing linked answers remain visible without an open control',()=>{
  const html=render([brief([question('q1','Question',null,{researchLinks:[{researchId:'deleted'}]})])]);
  assert.match(html,/Saved answer unavailable/);assert.equal(button(html,'open-brief-research'),'');
});

test('completed filter includes a brief containing only a resolved question',()=>{
  const record=brief([question('q1','Resolved only question','resolved')]);
  assert.match(render([record],'complete'),/<h3>Resolved only question<\/h3>/);
  assert.doesNotMatch(render([record],'open'),/<h3>Resolved only question<\/h3>/);
});

test('composer exposes exact optional point and quote with safe escaped markup',()=>{
  assert.equal(briefResearchComposerHTML({origin:null}),'');
  const html=briefResearchComposerHTML({origin:{...origin,text:'<script>Point</script>',evidence:'Exact <b>quote</b>\nsecond line'}});
  assert.doesNotMatch(checkbox(html),/checked|disabled/);
  assert.match(html,/&lt;script&gt;Point&lt;\/script&gt;/);assert.match(html,/Exact &lt;b&gt;quote&lt;\/b&gt;\nsecond line/);
  assert.match(html,/also shared only when selected/);assert.match(html,/cannot assign a meeting owner or establish meeting agreement/);
  assert.equal(button(html,'clear-brief-research-origin').includes('disabled'),false);
  const busy=briefResearchComposerHTML({origin,includeQuote:true,current:false,busy:true});
  assert.match(checkbox(busy),/checked/);assert.match(checkbox(busy),/disabled/);
  assert.match(button(busy,'clear-brief-research-origin'),/disabled/);
  assert.match(busy,/This question has changed/);
});

test('attachment control requires completion, source citation and current evidence',()=>{
  const run={state:'complete',briefOrigin:origin,sources:[{url:'https://example.com/source'}]};
  const available=briefResearchResultHTML({run,canAttach:true});
  assert.doesNotMatch(button(available,'attach-brief-research'),/disabled/);
  assert.match(available,/Attach answer to question/);assert.match(available,/Attaching an answer does not resolve the question/);
  for(const options of [{run:{...run,state:'cancelled'},canAttach:true},{run,canAttach:false},{run,canAttach:true,attaching:true},
    {run:{...run,sources:[{url:'javascript:alert(1)'}]},canAttach:true}]){
    assert.match(button(briefResearchResultHTML(options),'attach-brief-research'),/disabled/);
  }
  const noSources=briefResearchResultHTML({run:{...run,sources:[]},canAttach:true});
  assert.match(noSources,/No web sources were returned\. Research again before attaching evidence\./);
  assert.equal(briefResearchResultHTML({run:{state:'complete'}}),'');
});

test('attached result remains linked without offering an automatic resolution action',()=>{
  const run={state:'complete',evidence:{briefOrigin:origin},sources:[{url:'https://example.com/'}]};
  const html=briefResearchResultHTML({run,attached:true,canAttach:true});
  assert.match(html,/Answer attached · retained with question/);
  assert.match(button(html,'attach-brief-research'),/disabled/);
  assert.ok(button(html,'back-to-brief-question'));
  assert.equal(button(html,'toggle-brief-question'),'');
  assert.match(html,/Resolve it separately in Follow through/);
});
