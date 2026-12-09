'use strict';
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const {scanLogs,stamp,clean,nativeId,folder}=require('./workbuddy-log.cjs');
const phases = Object.freeze({ running:'运行中', completed:'已完成', waiting:'待处理', failed:'执行失败', planning:'规划中', stopped:'已停止', unknown:'状态未知' });
const isMissing = e => ['ENOENT','ENOTDIR'].includes(e.code);
const dbFile = root => path.join(root,'workbuddy.db');
const userHome = os.homedir();

async function inspect(root) {
  const actual=await fs.realpath(root);
  const [db,projects]=await Promise.all([fs.lstat(dbFile(actual)),fs.lstat(path.join(actual,'projects'))]);
  if(!db.isFile()||db.isSymbolicLink()||!projects.isDirectory()||projects.isSymbolicLink())throw new Error('INVALID_SOURCE');
  return actual;
}
async function discover(home, local, roaming) {
  const candidates = ['.workbuddy','.workbuddy-b','.workbuddy-c','workbuddy'].map(x=>path.join(home,x));
  for (const base of [local,roaming]) if (base) candidates.push(path.join(base,'WorkBuddy'),path.join(base,'WorkBuddy','.workbuddy'));
  const found = [];
  for (const dir of candidates) {
    let actual; try { actual=await inspect(dir); } catch { continue; }
    if (!found.some(x=>x.root.toLowerCase()===actual.toLowerCase())) found.push({ root:actual, label:'实例 '+String.fromCharCode(65+found.length) });
  }
  return found;
}
async function statMaybe(p) {
  try { const s=await fs.lstat(p,{bigint:true}); return s.isFile()? [s.dev,s.ino,s.size,s.mtimeNs,s.ctimeNs].map(String).join(':'): '!'; }
  catch(e) { if (isMissing(e)) return null; throw e; }
}
async function stamps(db) { return Promise.all([db,db+'-wal',db+'-journal'].map(statMaybe)); }
const bytes=s=>Number(s.split(':')[2]);
async function withSnapshot(root, reader, cached = null) {
  const db=dbFile(root);
  const initial=await stamps(db);
  if(cached&&initial[0]&&JSON.stringify(initial)===cached.stamp)return cached;
  const dir=await fs.mkdtemp(path.join(os.tmpdir(),'buddydesk-db-'));
  try {
    for(let attempt=0;attempt<3;attempt++) {
      const [main,wal,journal]=await stamps(db);
      if(!main || main==='!' || wal==='!' || journal!==null || bytes(main)+(wal?bytes(wal):0)>128*1024*1024) throw new Error('SOURCE_BUSY_OR_LARGE');
      const copy=path.join(dir,'snapshot.db');
      for(const suffix of ['','-wal','-shm']) await fs.rm(copy+suffix,{force:true});
      await fs.copyFile(db,copy);
      if(wal && bytes(wal)>0) await fs.copyFile(db+'-wal',copy+'-wal');
      if(JSON.stringify([main,wal,journal])!==JSON.stringify(await stamps(db))) continue;
      const snapshot=new DatabaseSync(copy);
      try { snapshot.exec('PRAGMA trusted_schema=OFF; PRAGMA query_only=ON;'); return {value:reader(snapshot),stamp:JSON.stringify([main,wal,journal]),identity:main.split(':',2).join(':')}; }
      finally { snapshot.close(); }
    }
    throw new Error('SOURCE_BUSY_OR_LARGE');
  } finally { await fs.rm(dir,{recursive:true,force:true}); }
}
function tableColumns(db, table) {
  if (!db.prepare('SELECT 1 FROM sqlite_schema WHERE name=? AND type=?').get(table,'table')) return new Set();
  return new Set(db.prepare('PRAGMA table_info('+table+')').all().map(r=>r.name));
}
function billedCredits(raw) {
  if(typeof raw!=='string'||!raw.length||raw.length>2*1024*1024)return null;
  let entries;
  try {
    const parsed=JSON.parse(raw);
    if(!parsed||Array.isArray(parsed)||typeof parsed!=='object')return null;
    entries=Object.entries(parsed);
  } catch {return null;}
  // Reject duplicate or aliased charge IDs rather than silently collapsing them.
  if(!entries.length || (raw.match(/:/g)||[]).length!==entries.length)return null;
  let total=0;
  for(const [id,value] of entries){
    if(!/^[0-9a-f]{32}$/.test(id)||typeof value!=='number'||!Number.isFinite(value)||value<0)return null;
    total+=value;
  }
  return Number.isFinite(total)?total:null;
}
function readRows(db) {
  const s=tableColumns(db,'sessions'), p=tableColumns(db,'spaces');
  if (!['id','deleted_at'].every(c=>s.has(c))) throw new Error('SCHEMA');
  const named=['title','custom_title','cwd','status','unread','last_activity_at','updated_at','created_at','group_id','group_title'];
  const hasSpaces=s.has('space_id') && ['id','name','status','deleted_at'].every(c=>p.has(c));
  const projections=named.map(c=>!s.has(c)?'NULL AS '+c:c==='unread'?"CASE WHEN typeof(s.unread)='integer' AND s.unread IN (0,1) THEN s.unread END AS unread":'s.'+c);
  const hasGroup=s.has('group_id');
  const groupKnown=(hasGroup||!s.has('group_title'))&&(hasSpaces||!s.has('space_id'))&&(hasGroup||hasSpaces);
  const auto=tableColumns(db,'automation_runs'), jobs=tableColumns(db,'automations');
  const runs=new Map(), conflicts=new Set();
  if(['automation_id','metadata_json','created_at'].every(c=>auto.has(c))&&['id','name','schedule_type'].every(c=>jobs.has(c))) {
    for (const row of db.prepare("SELECT a.id, a.name, r.metadata_json, r.created_at FROM automation_runs r JOIN automations a ON a.id=r.automation_id WHERE a.schedule_type='recurring' ORDER BY r.created_at DESC LIMIT 3000").all()) {
      let m;try{m=JSON.parse(row.metadata_json);}catch{continue;}
      if(!m || typeof m!=='object')continue;
      const ids=[m.sessionId,m.conversationId].filter(x=>typeof x==='string'&&x);
      if(!ids.length||new Set(ids).size!==1)continue;
      const id=ids[0], prev=runs.get(id);
      if(prev&&prev.id!==row.id)conflicts.add(id);
      if(!prev)runs.set(id,{id:row.id,name:clean(row.name),time:stamp(row.created_at)});
    }
  }
  const sql='SELECT s.id, '+projections.join(', ')+', '+(hasSpaces?'p.name AS space_name, p.id AS space_key':'NULL AS space_name, NULL AS space_key')+' FROM sessions s'+
    (hasSpaces?" LEFT JOIN spaces p ON p.id=s.space_id AND p.status='active' AND p.deleted_at<=0":'')+' WHERE s.deleted_at IS NULL';
  const dedupe=new Map();
  for(const r of db.prepare(sql).iterate()){
    const id=nativeId(r.id);if(!id)continue;
    if(dedupe.has(id)){dedupe.set(id,null);continue;}
    const explicit=nativeId(r.group_id), hasExplicit=r.group_id!==null&&r.group_id!==undefined&&r.group_id!=='';
    const space=hasExplicit?null:nativeId(r.space_key);
    const schedule=conflicts.has(id)?null:runs.get(id)||null;
    const updated=stamp(r.updated_at), activity=stamp(r.last_activity_at), created=stamp(r.created_at);
    dedupe.set(id,{id,schedule,updated,activity,created,native:clean(r.status).toLowerCase(),
      custom:clean(r.custom_title),title:clean(r.title),folder:folder(r.cwd),
      group:explicit?clean(r.group_title):space?clean(r.space_name):'',
      groupKey:explicit?'group:'+explicit:space?'space:'+space:null,
      groupKnown:!!(explicit||space||(!hasExplicit&&groupKnown)),
      nativeUnread:r.unread===0||r.unread===1?r.unread:null});
  }
  const rows=[...dedupe.values()].filter(Boolean).sort((a,b)=>Math.max(b.activity,b.updated,b.created)-Math.max(a.activity,a.updated,a.created)||a.id.localeCompare(b.id)).slice(0,1500);
  const usage=tableColumns(db,'session_usage');
  if(usage.has('session_id')&&usage.has('credit_json')&&db.prepare('PRAGMA table_info(session_usage)').all().some(r=>r.name==='session_id'&&r.pk===1)){
    const query=db.prepare("SELECT CASE WHEN typeof(credit_json)='text' AND length(credit_json)<=2097152 THEN credit_json END AS credit_json FROM session_usage WHERE session_id COLLATE BINARY=? LIMIT 2");
    for(const row of rows){
      const matches=query.all(row.id);
      row.credits=matches.length===1?billedCredits(matches[0].credit_json):null;
    }
  }
  return rows;
}
function resolveNative(r, log, now){
  if(!log?.prompt||log.uncertain||log.terminalConflict)return ['unknown',false];
  if(log.terminal && log.terminalAt>=log.prompt)return [log.terminal,false];
  const update=r.updated, at=log.prompt, act=log.activity;
  if(!update||update>now+2000)return ['unknown',false];
  if(r.native==='pending'&&update>=at)return ['waiting',false];
  if(r.native==='working'&&(update>=at-2000||(update>=at-30000&&act>=at)))return ['running',false];
  if(r.native==='planning'&&update>=at)return ['planning',false];
  // DB terminal status alone isn't a turn record: renames and moves also update
  // updated_at. Confirm assistant/tool activity linked to the current prompt.
  if(r.native==='completed'&&act>at&&r.activity>=act&&update>=r.activity)return ['completed',true];
  return ['unknown',false];
}
function merge(rows, logs, now, identity, logsAvailable=true){
  return rows.flatMap(r=>{
    const log=logs.get(r.id);
    const time=r.schedule?.time||Math.max(r.activity,log?.lastUser||0,log?.reply||0)||r.created||r.updated;
    if (!time || time>now+60000)return [];
    const [phase,historicalStatus]=resolveNative(r,log,now);
    // A default unread zero isn't an observed read. The paired read revision must
    // contain a genuine native activity and a verified/absent log, never updated_at.
    const readEvidence=r.nativeUnread!==null&&r.activity&&(log&&!log.uncertain&&!log.terminalConflict||!log&&logsAvailable)?
      JSON.stringify([identity,r.activity,log?.requestKey||null,log?.reply||0]):null;
    return [{id:r.id,title:r.custom||r.schedule?.name||r.title||log?.title||'无标题会话',
      group:r.group,groupKey:r.groupKey, groupKnown:r.groupKnown,
      folder:r.folder||log?.workspace||'工作目录未识别',
      time,phase,historicalStatus,revision:r.activity||r.updated,credits:r.credits??null,
      nativeUnread:r.nativeUnread,readEvidence,unread:r.nativeUnread===1,schedule:!!r.schedule,scheduleId:r.schedule?.id||null}];
  }).sort((a,b)=>b.time-a.time||a.id.localeCompare(b.id));
}
function readData(db, now=Date.now()) { return merge(readRows(db),new Map(),now,'direct'); }
function createScanner(){
  const roots=new Map();
  return async function scan(requested) {
    const root=await inspect(requested);
    const old=roots.get(root);
    const snapshot=await withSnapshot(root,readRows,old?.snapshot);
    const now=Date.now();
    const base=old?.snapshot.identity===snapshot.identity?old?.logCache:undefined;
    const logResult=await scanLogs(root,new Set(snapshot.value.map(r=>r.id)),now,base);
    roots.set(root,{snapshot,logCache:logResult.cache});
    // Production uses one scanner per worker, but cap defensively when reused.
    if(roots.size>8)roots.delete(roots.keys().next().value);
    return merge(snapshot.value,logResult.result,now,snapshot.identity,logResult.available);
  };
}
const scan=createScanner();
function demo(now=Date.now(),offset=0) {
  const titles=['核对发布清单','整理会上行动项','每小时归档提醒','准备界面评审','补充验收记录','汇总接口联调结果','检查采集状态','整理测试样例','每小时归档提醒','回看交接文档','规划下一轮迭代','更新说明文档'];
  return titles.map((title,i)=>({id:'sample-'+i,title,group:i%3?'示例协作组':'',groupKey:i%3?'space:sample-collaboration':null,groupKnown:true,folder:i%2?'项目资料':'演示目录',
    time:now-[8,12,32,23,42,48,65,83,37,100,190,340][i]*60000,
    credits:[268,184,120,0,null,96,23.125,31,205,48,51,63][i],phase:[...Object.keys(phases)][(i+offset)%7],revision:now,readEvidence:i%4===1||i%4===3?'sample-revision-'+i:null,nativeUnread:i%4===1?1:0,read:i%4===3,unread:i%4===1,schedule:[2,8].includes(i),scheduleId:[2,8].includes(i)?'sample-job':null})).sort((a,b)=>b.time-a.time);
}
module.exports={phases,scan,readData,discover,inspect,demo,userHome,createScanner};
