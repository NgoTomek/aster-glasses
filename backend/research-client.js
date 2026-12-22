const MAX_EVENT=128*1024,MAX_TOTAL=2*1024*1024;
/** Parse byte chunks, including split UTF-8 characters and split SSE frames. */
export async function consumeEvents(reader,onEvent,signal){
  const decoder=new TextDecoder();let buffer='',total=0,terminal=false;
  const dispatch=frame=>{
    if(frame.length>MAX_EVENT)throw new Error('A research update was too large.');
    const data=frame.split(/\r?\n/).filter(line=>line.startsWith('data:')).map(line=>line.slice(5).trimStart()).join('\n');
    if(!data||data==='[DONE]')return;
    let event;try{event=JSON.parse(data);}catch{throw new Error('Aster received an unreadable research update.');}
    if(!event||typeof event!=='object'||typeof event.type!=='string')throw new Error('Aster received an invalid research update.');
    if(terminal)throw new Error('Aster received text after the answer was finished.');
    onEvent(event);if(event.type==='done'||event.type==='error')terminal=true;
  };
  try{
    while(true){
      if(signal?.aborted)throw new DOMException('Request cancelled.','AbortError');
      const {done,value}=await reader.read();
      if(done){buffer+=decoder.decode();break;}
      total+=value.byteLength;if(total>MAX_TOTAL)throw new Error('The research response was too large.');
      buffer+=decoder.decode(value,{stream:true});
      let separator;while((separator=/\r?\n\r?\n/.exec(buffer))){const frame=buffer.slice(0,separator.index);buffer=buffer.slice(separator.index+separator[0].length);dispatch(frame);}
      if(buffer.length>MAX_EVENT)throw new Error('A research update was too large.');
    }
    if(buffer.trim())dispatch(buffer);
    if(!terminal)throw new Error('The connection ended before the answer finished. Retry to get a complete result.');
  }catch(error){await reader.cancel().catch(()=>{});throw error;}
  finally{reader.releaseLock?.();}
}
export async function streamAnswer(task,{token,signal,onEvent,fetchImpl=fetch}={}){
  const response=await fetchImpl('/api/ask/stream',{method:'POST',headers:{'Content-Type':'application/json','X-Aster-Token':token||''},body:JSON.stringify(task),signal});
  if(!response.ok){let data;try{data=await response.json();}catch{}throw new Error(data?.error?.message||'Aster could not start this request. Try again.');}
  if(!response.headers.get('Content-Type')?.includes('text/event-stream')||!response.body)throw new Error('This server does not support streaming yet. Restart Aster to load the latest build.');
  return consumeEvents(response.body.getReader(),onEvent,signal);
}
