import {icon} from './icons.js';
import {escapeHTML as e,safeURL} from './core.js';

const off=value=>value?'disabled':'';
const originOf=run=>run?.briefOrigin||run?.evidence?.briefOrigin;
const hasWebSources=run=>Array.isArray(run?.sources)&&run.sources.some(source=>safeURL(source?.url));

/** The banner exposes the exact point and quote the optional context shares. */
export function briefResearchComposerHTML({origin,includeQuote=false,current=true,busy=false}){
  if(!origin)return '';
  return `<section class="brief-research-origin" aria-label="Reviewed question behind this research"><div class="brief-research-origin-heading"><div><span class="overline">From a reviewed question</span><h3>${e(origin.text)}</h3><p>${e(origin.sourceTitle||'Meeting')}</p></div><button class="button small" data-action="clear-brief-research-origin" ${off(busy)}>${icon('close')}Remove link</button></div>${!current?'<p class="stale">This question has changed. Return to the reviewed point before attaching a new answer.</p>':''}<label class="research-check brief-research-share"><input type="checkbox" id="research-use-brief-context" ${includeQuote?'checked':''} ${off(busy)}><span>Include the reviewed point and its meeting quote</span></label><p class="hint">Your research question is sent to OpenAI. The point and quote below are also shared only when selected. The rest of the meeting stays out of this request.</p><details class="brief-quote brief-research-quote"><summary>${icon('file')}${includeQuote?'Included point and quote':'Preview optional point and quote'}</summary><p class="brief-research-point">${e(origin.text)}</p><blockquote>${e(origin.evidence)}</blockquote></details><p class="hint">Web evidence can help investigate this point. It cannot assign a meeting owner or establish meeting agreement.</p></section>`;
}

/** Attaching evidence and resolving a question are separate explicit choices. */
export function briefResearchResultHTML({run,attached=false,canAttach=false,attaching=false}){
  const origin=originOf(run);if(!origin)return '';
  const complete=run.state==='complete',sources=hasWebSources(run),available=complete&&sources&&canAttach&&!attaching&&!attached;
  const hint=attached?'This answer is kept with the question. Resolve it separately in Follow through when you are ready.':
    !complete?'Finish this research before attaching an answer.':
    !sources?'No web sources were returned. Research again before attaching evidence.':
    !canAttach&&!attaching?'This answer cannot be attached to the current question. Research again from that point.':
    'Keep this answer with the question, then decide yourself whether the question is resolved.';
  return `<section class="brief-research-result" aria-label="Keep research with its reviewed question"><div><span class="overline">${attached?'Answer attached · retained with question':'Follow the question through'}</span><h3>${e(origin.text)}</h3><p>${hint}</p></div><div class="brief-research-result-actions"><button class="button small primary" data-action="attach-brief-research" ${off(!available)}>${icon(attached?'check':'bookmark')}${attached?'Answer attached':attaching?'Attaching…':'Attach answer to question'}</button><button class="button small" data-action="back-to-brief-question">${icon('back')}Return to question</button></div><p class="hint">Web evidence does not assign an owner or establish agreement in the meeting. Attaching an answer does not resolve the question.</p></section>`;
}
