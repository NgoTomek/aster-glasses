export const TOOL_CATALOG=[
  {id:'web_search',title:'Web research',icon:'globe',description:'Find current information and original sources.',action:'tool-web',local:false},
  {id:'memory_search',title:'Saved memory',icon:'book',description:'Find the notes and answers you chose to keep.',action:'tool-memory',local:true},
  {id:'calculate',title:'Calculator',icon:'plus',description:'Work out percentages, costs, and arithmetic.',action:'tool-calculate',local:true},
  {id:'meeting_context',title:'Meeting context',icon:'file',description:'Bring the current discussion into your research.',action:'tool-context',local:true}
];
export function toolLabel(id){return TOOL_CATALOG.find(tool=>tool.id===id)?.title||id;}
export function toolAvailable(tool,status){return tool.local&&(tool.id!=='calculate'||status.tools?.includes('calculate'))||tool.id==='web_search'&&status.configured;}
