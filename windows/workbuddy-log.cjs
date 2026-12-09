'use strict';
const fs=require('node:fs/promises');
const path=require('node:path');
const KB=1024, MAX_FILE=1024*KB, HEAD=160*KB, TAIL=MAX_FILE-HEAD, MAX_TOTAL=32*MAX_FILE;
function stamp(v) {
  if(v===null||v===undefined||v==='')return 0;
  const n=typeof v==='number'||typeof v==='bigint'||typeof v==='string'&&/^[0-9]+(?:\.[0-9]+)?$/.test(v)?Number(v):NaN;
  const ms=Number.isFinite(n)?(n>=1e11?n:n*1000):typeof v==='string'?Date.parse(v):NaN;
  return Number.isFinite(ms)&&ms>0&&ms<8640000000000000?Math.trunc(ms):0;
}
const clean=(v,cap=200)=>typeof v==='string'?v.replace(/[\u0000-\u001f\u007f]/g,' ').trim().slice(0,cap):'';
const nativeId=v=>typeof v==='string'&&v.length<=220&&v.trim()===v&&v.length>0&&!/[\u0000-\u001f\u007f]/.test(v)?v:null;
const recordId=nativeId;
const requestIds=(x,p)=>new Set([x.requestId,x.rootRequestId,p.conversationRequestId,p.rootRequestId].map(recordId).filter(Boolean));
const folder=v=>clean(path.win32.basename(typeof v==='string'?v.replace(/[/\\]+$/,''):''),200);
function shortTitle(value) {
  if(Array.isArray(value))value=value.filter(x=>x&&['text','input_text'].includes(x.type)).map(x=>x.text).find(x=>typeof x==='string');
  if(typeof value!=='string')return '';
  const bare=value.replace(/<system-reminder\b[^>]*>[\s\S]*?<\/system-reminder>/gi,'');
  if(/<system-reminder\b/i.test(bare))return '';
  const user=/<user_query>([\s\S]*?)(?:<\/user_query>|$)/i.exec(bare);
  return clean((user?user[1]:bare).trim().split(/\r?\n/,1)[0],80);
}
function terminal(x){
  const r=String(x.stopReason??'').toLowerCase();
  if(['cancelled','canceled','stopped','cancel','interrupted','killed','user_cancelled'].includes(r))return 'stopped';
  if(x.error&&typeof x.error==='object'||['error','max_turn_requests','failed'].includes(r))return 'failed';
  return r==='end_turn'?'completed':null;
}
function parse(parts,id,now=Date.now()) {
  let prompt=null,title='', titleAt=0, fallback='', workspace='', lastUser=0, reply=0;
  const terminals=[], events=[], parents=new Map();
  for (const part of parts) for(const line of part.split('\n')) {
    if(!line||line.length>MAX_FILE)continue;
    let x;try{x=JSON.parse(line);}catch{continue;}
    if(!x||typeof x!=='object'||Array.isArray(x)||typeof x.type!=='string')continue;
    if(x.sessionId!==undefined&&x.sessionId!==id)continue;
    const at=stamp(x.timestamp); if(!at||at>now+2000)continue;
    const provider=x.providerData&&typeof x.providerData==='object'?x.providerData:{};
    const mid=recordId(x.id),parent=recordId(x.parentId)||recordId(x.logicalParentId);
    if(mid&&parent){ if(parents.has(mid)&&parents.get(mid)!==parent)parents.set(mid,null);else parents.set(mid,parent); }
    const exactSession=x.sessionId===id;
    if(x.type==='ai-title'&&exactSession&&at>=titleAt){
      const named=shortTitle(x.aiTitle);
      if(named){title=named;titleAt=at;}
    }
    if(x.type==='message'&&x.role==='user'&&exactSession&&provider.startsNewUserRequest!==false&&provider.isMeta!==true&&provider.__codebuddyInteractionType!=='notification'){
      if(!fallback)fallback=shortTitle(x.content);
      if(!workspace)workspace=folder(x.cwd);
      lastUser=Math.max(lastUser,at);
      if(!prompt||at>=prompt.at)prompt={at,id:mid,requests:requestIds(x,provider)};
    }
    if(x.type==='message'&&x.role==='assistant'&&exactSession&&shortTitle(x.content))reply=Math.max(reply,at);
    if(x.type==='message'&&x.role==='assistant'||['reasoning','function_call','function_call_result'].includes(x.type))events.push({at,parent,ids:requestIds(x,provider)});
    if(x.type==='acp-terminal-state'){
      const phase=terminal(x);if(phase)terminals.push({at,parent,ids:requestIds(x,provider),phase});
    }
  }
  function belongs(event){
    if(!prompt||event.at<prompt.at)return false;
    if(prompt.requests.size&&event.ids.size)return [...event.ids].some(x=>prompt.requests.has(x));
    if(!prompt.id)return false;
    const visited=new Set();
    for(let at=event.parent;at&&!visited.has(at)&&visited.size<200;at=parents.get(at)){
      if(at===prompt.id)return true;
      visited.add(at);
    }
    return false;
  }
  let latest=null,conflict=false;
  for(const event of terminals)if(belongs(event)){
    if(!latest||event.at>latest.at){latest=event;conflict=false;}
    else if(event.at===latest.at&&event.phase!==latest.phase)conflict=true;
  }
  let activity=0;
  for(const event of events)if(belongs(event))activity=Math.max(activity,event.at);
  return {title:title||fallback,workspace,lastUser,reply,prompt:prompt?.at||0,requestKey:prompt?[prompt.at,prompt.id||'',...Array.from(prompt.requests).sort()].join('\u001f'):null,activity,terminal:conflict?null:latest?.phase||null,terminalConflict:conflict,terminalAt:latest?.at||0};
}
function complete(buf,skipStart){
  const first=skipStart?buf.indexOf(10)+1:0,last=buf.lastIndexOf(10);
  if(last<0||skipStart&&first===0||first>last)return '';
  return buf.toString('utf8',first,last+1);
}
const fileKey=s=>[s.dev,s.ino,s.size,s.mtimeNs,s.ctimeNs].join(':');
async function readRange(fh,offset,len) {
  const out=Buffer.allocUnsafe(len);
  let used=0;while(used<len){const {bytesRead}=await fh.read(out,used,len-used,offset+used);if(!bytesRead)break;used+=bytesRead;}
  return out.subarray(0,used);
}
async function readLog(filename, stat, id, now){
  const fh=await fs.open(filename,'r');
  try{
    if(fileKey(await fh.stat({bigint:true}))!==fileKey(stat))return null;
    const size=Number(stat.size);
    if(!Number.isSafeInteger(size)||size<0)return null;
    const parts=size<=MAX_FILE?[complete(await readRange(fh,0,size),false)]:
      [complete(await readRange(fh,0,HEAD),false),complete(await readRange(fh,size-TAIL,TAIL),true)];
    if(fileKey(await fh.stat({bigint:true}))!==fileKey(stat))return null;
    const parsed=parse(parts,id,now);
    // A split large log can hide a newer prompt between the sampled head and tail.
    // Never use the head's turn as proof unless the tail itself includes a prompt.
    if(size>MAX_FILE&&!parse([parts[1]],id,now).prompt)
      Object.assign(parsed,{prompt:0,requestKey:null,activity:0,terminal:null,terminalAt:0,terminalConflict:false,uncertain:true});
    return parsed;
  }finally{await fh.close();}
}
async function scanLogs(root, ids, now, previous=new Map()){
  const result=new Map(),cache=new Map(),paths=new Map();
  const project=path.join(root,'projects'), dir=await fs.lstat(project);
  if(dir.isSymbolicLink()||!dir.isDirectory())return {result,cache,available:false};
  let entries=[];try{entries=await fs.readdir(project,{withFileTypes:true});}catch{return {result,cache,available:false};}
  async function collect(base,list) {
    for(const f of list){
      if(f.isSymbolicLink()||!f.isFile()||path.extname(f.name).toLowerCase()!=='.jsonl')continue;
      const id=path.basename(f.name,path.extname(f.name));
      if(!ids.has(id))continue;
      const file=path.join(base,f.name);
      if(paths.has(id))paths.set(id,null);else paths.set(id,file);
    }
  }
  await collect(project,entries);
  let skippedDirs=entries.filter(x=>x.isDirectory()&&!x.isSymbolicLink()).length>1000;
  for(const entry of entries.filter(x=>x.isDirectory()&&!x.isSymbolicLink()).slice(0,1000)){
    const base=path.join(project,entry.name);
    try{const s=await fs.lstat(base);if(!s.isSymbolicLink()&&s.isDirectory())await collect(base,await fs.readdir(base,{withFileTypes:true}));}
    catch{skippedDirs=true;}
  }
  let budget=MAX_TOTAL;
  const ordered=[...ids].filter(id=>paths.has(id));
  for(let i=0;i<ordered.length;i+=12)await Promise.all(ordered.slice(i,i+12).map(async id=>{
    const file=paths.get(id);
    if(!file){result.set(id,{uncertain:true});return;}
    try{
      const stat=await fs.lstat(file,{bigint:true});
      if(stat.isSymbolicLink()||!stat.isFile()){result.set(id,{uncertain:true});return;}
      const key=fileKey(stat), old=previous.get(file);
      if(old?.key===key){cache.set(file,old);result.set(id,old.parsed);return;}
      const cost=Math.min(Number(stat.size),MAX_FILE);
      if(cost>budget){result.set(id,{uncertain:true});return;} budget-=cost;
      const parsed=await readLog(file,stat,id,now);
      if(!parsed){result.set(id,{uncertain:true});return;}
      cache.set(file,{key,parsed});result.set(id,parsed);
    }catch{result.set(id,{uncertain:true});}
  }));
  return {result,cache,available:!skippedDirs};
}
module.exports={scanLogs,parse,stamp,clean,nativeId,folder};
