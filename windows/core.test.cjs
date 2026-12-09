'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const os=require('node:os');
const path=require('node:path');
const fs=require('node:fs/promises');
const {DatabaseSync}=require('node:sqlite');
const {scan,inspect,discover,demo,phases}=require('./core.cjs');
const {Worker}=require('node:worker_threads');
const {once}=require('node:events');
const {performance}=require('node:perf_hooks');
const prompt=(sid,time,req='request-'+sid)=>({sessionId:sid,id:'prompt-'+time,type:'message',role:'user',timestamp:time,providerData:{conversationRequestId:req}});
const reply=(sid,time,req='request-'+sid)=>({sessionId:sid,id:'reply-'+time,type:'message',role:'assistant',content:'演示回复',timestamp:time,providerData:{conversationRequestId:req}});
const terminal=(sid,time,reason,req='request-'+sid)=>({sessionId:sid,type:'acp-terminal-state',timestamp:time,requestId:req,stopReason:reason});
async function append(root,id,...records) {
  const dir=path.join(root,'projects','fixture');
  await fs.mkdir(dir,{recursive:true});
  await fs.appendFile(path.join(dir,id+'.jsonl'),records.map(x=>JSON.stringify(x)+'\n').join(''));
}
async function fixture(t) {
  const tmp=await fs.mkdtemp(path.join(os.tmpdir(),'buddydesk-fixture-'));
  const root=path.join(tmp,'.workbuddy');await fs.mkdir(path.join(root,'projects'),{recursive:true});
  const file=path.join(root,'workbuddy.db'), db=new DatabaseSync(file);
  t.after(async()=>{db.close();await fs.rm(tmp,{force:true,recursive:true});});
  return {tmp,root,file,db};
}
const schema="CREATE TABLE sessions(id TEXT PRIMARY KEY, title TEXT, custom_title TEXT, cwd TEXT, status TEXT, unread INTEGER, last_activity_at INTEGER, updated_at INTEGER, created_at INTEGER, group_id TEXT, group_title TEXT, space_id TEXT, deleted_at INTEGER); CREATE TABLE spaces(id TEXT, name TEXT, status TEXT, deleted_at INTEGER);";
test('Reads the verified group and native unread without modifying source files',async t=>{
  const {root,file,db}=await fixture(t), now=Date.now();db.exec(schema);
  db.prepare('INSERT INTO spaces VALUES (?,?,?,?)').run('space1','演示协作','active',-1);
  const put=db.prepare('INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)');
  put.run('one','默认标题','用户标题','D:\\projects\\数据目录','completed',1,now-300,now-100,now-2000,null,null,'space1',null);
  put.run('deleted','不可显示',null,null,'completed',1,now-200,now-100,now-2000,null,null,'space1',now);
  await append(root,'one',prompt('one',now-900),reply('one',now-400));
  const before=await fs.readFile(file), rows=await scan(root);
  assert.equal(rows.length,1);assert.equal(rows[0].title,'用户标题');assert.equal(rows[0].group,'演示协作');
  assert.equal(rows[0].folder,'数据目录');assert.equal(rows[0].unread,true);
  assert.equal(rows[0].phase,'completed');assert.equal(rows[0].historicalStatus,true);assert.equal(rows[0].groupKey,'space:space1');assert.deepEqual(await fs.readFile(file),before);
  assert.deepEqual((await fs.readdir(root)).sort(),['projects','workbuddy.db']);
});
test('Reads committed WAL, leaves source WAL and SHM byte-identical',async t=>{
  const {root,file,db}=await fixture(t), now=Date.now();
  db.exec("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; "+schema);
  const put=db.prepare('INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)');
  put.run('w','正在运行',null,'C:\\Work','working',0,now-200,now-100,now-2000,'g','显式分组','missing',null);
  put.run('stale','不再假定运行',null,null,'working',0,now-130000,now-120000,now-200000,'g2',null,'missing',null);
  await append(root,'w',prompt('w',now-300));
  const files=[file,file+'-wal',file+'-shm'];const previous=await Promise.all(files.map(x=>fs.readFile(x)));
  const rows=await scan(root);assert.equal(rows.length,2);assert.equal(rows[0].phase,'running');assert.equal(rows[0].group,'显式分组');assert.equal(rows[0].groupKey,'group:g');
  assert.equal(rows[1].phase,'unknown');assert.equal(rows[1].group,'');assert.deepEqual(await Promise.all(files.map(x=>fs.readFile(x))),previous);
});
test('Without verified labels, falls back; legacy schema does not invent read status',async t=>{
  const {root,db}=await fixture(t), now=Date.now();
  db.exec("CREATE TABLE sessions(id TEXT,title TEXT,created_at INTEGER,deleted_at INTEGER);");
  db.prepare('INSERT INTO sessions VALUES (?,?,?,NULL)').run('id','旧会话',now);
  const [row]=await scan(root);assert.equal(row.group,'');assert.equal(row.phase,'unknown');assert.equal(row.unread,false);
});
test('Recognizes recurring runs only with exact session identity; excludes conflicts',async t=>{
  const {root,db}=await fixture(t), now=Date.now();db.exec(schema+" CREATE TABLE automations(id TEXT,name TEXT,schedule_type TEXT); CREATE TABLE automation_runs(automation_id TEXT,metadata_json TEXT,created_at INTEGER);");
  db.exec("INSERT INTO automations VALUES ('a','每小时作业','recurring'),('b','临时作业','once'),('c','不同作业','recurring');");
  const put=db.prepare('INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)');
  const run=db.prepare('INSERT INTO automation_runs VALUES (?,?,?)');
  for (const id of ['recurring','once','conflict'])put.run(id,id,null,null,'completed',0,now,now,now,null,null,null,null);
  run.run('a','{"sessionId":"recurring"}',now);run.run('b','{"sessionId":"once"}',now);
  run.run('a','{"sessionId":"conflict"}',now);run.run('c','{"sessionId":"conflict"}',now);
  const rows=Object.fromEntries((await scan(root)).map(x=>[x.id,x]));
  assert.equal(rows.recurring.scheduleId,'a');assert.equal(rows.recurring.title,'每小时作业');
  assert.equal(rows.once.schedule,false);assert.equal(rows.conflict.schedule,false);
});
test('Discovery checks only known roots and does not consider the home folder a source',async t=>{
  const {root,tmp}=await fixture(t);assert.equal(await inspect(root),await fs.realpath(root));
  await assert.rejects(inspect(tmp));assert.equal((await discover(tmp,null,null)).length,1);
});
test('Demo contains seven statuses and no external paths',()=>{const r=demo();assert.equal(r.length,12);assert.equal(new Set(r.map(x=>x.phase)).size,Object.keys(phases).length);assert.equal(r.filter(x=>x.scheduleId==='sample-job').length,2);});
test('Only exact latest-turn terminal wins; stale session completion and unrelated request cannot leak',async t=>{
  const {root,db}=await fixture(t), now=Date.now();db.exec(schema);
  db.prepare('INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)').run('one','演示',null,null,'completed',0,now-100,now-100,now-9000,null,null,null,null);
  await append(root,'one',prompt('one',now-3000,'before'),reply('one',now-2900,'before'),terminal('one',now-2800,'end_turn','before'),
    prompt('one',now-1500,'current'),terminal('one',now-1000,'end_turn','before'));
  assert.equal((await scan(root))[0].phase,'unknown');
  await append(root,'one',reply('one',now-800,'current'),terminal('one',now-600,'error','current'));
  const [failed]=await scan(root);assert.equal(failed.phase,'failed');assert.equal(failed.historicalStatus,false);
  await append(root,'one',prompt('one',now-550,'new'),terminal('one',now-500,'cancelled','new'));
  assert.equal((await scan(root))[0].phase,'stopped');
});
test('Running/pending and historical completion require current-turn evidence',async t=>{
  const {root,db}=await fixture(t), now=Date.now();db.exec(schema);
  const put=db.prepare('INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)');
  for(const [id,state] of [['running','working'],['pending','pending'],['past','completed'],['unproven','completed'],['plan','planning']])
    put.run(id,id,null,null,state,0,now-500,now-200,now-9000,null,null,null,null);
  for(const id of ['running','pending','past','plan'])await append(root,id,prompt(id,now-900),reply(id,now-600));
  const byId=Object.fromEntries((await scan(root)).map(r=>[r.id,r]));
  assert.equal(byId.running.phase,'running');assert.equal(byId.pending.phase,'waiting');assert.equal(byId.plan.phase,'planning');
  assert.equal(byId.past.phase,'completed');assert.equal(byId.past.historicalStatus,true);
  assert.equal(byId.unproven.phase,'unknown');
});
test('An unread transition exposes matching revision only on same content, never auto marks read',async t=>{
  const {root,db}=await fixture(t), now=Date.now();db.exec(schema);
  db.prepare('INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)').run('one','演示',null,null,'completed',1,now-100,now-100,now-9000,null,null,null,null);
  await append(root,'one',prompt('one',now-900),reply('one',now-700));
  const [first]=await scan(root);assert.equal(first.nativeUnread,1);assert.ok(first.readEvidence);
  db.prepare('UPDATE sessions SET unread=0,updated_at=?').run(now);
  const [same]=await scan(root);assert.equal(same.nativeUnread,0);assert.equal(same.readEvidence,first.readEvidence);assert.equal(same.read,undefined);
  await append(root,'one',prompt('one',now-600,'next'));
  const [changed]=await scan(root);assert.notEqual(changed.readEvidence,first.readEvidence);
  db.exec("UPDATE sessions SET unread='0'");
  // INTEGER affinity may normalize '0'; a definitely invalid value is unknown.
  db.exec("UPDATE sessions SET unread='unset'");
  assert.equal((await scan(root))[0].nativeUnread,null);
});
test('Only active exact spaces supply a group key, and unknown membership stays distinct',async t=>{
  const {root,db}=await fixture(t), now=Date.now();db.exec(schema);
  db.exec("INSERT INTO spaces VALUES ('active','Group','active',-1),('removed','Wrong','active',1),('inactive','Wrong','disabled',-1);");
  const put=db.prepare('INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)');
  for(const name of ['active','removed','inactive'])put.run(name,name,null,null,'pending',0,now,now,now,null,null,name,null);
  const rows=Object.fromEntries((await scan(root)).map(x=>[x.id,x]));
  assert.equal(rows.active.groupKey,'space:active');assert.equal(rows.removed.groupKey,null);assert.equal(rows.inactive.groupKey,null);
  assert.equal(rows.removed.group,'');
});
test('Read-only JSONL fallback produces draft title, directory and exact parent-chain stop',async t=>{
  const {root,db}=await fixture(t), now=Date.now();db.exec(schema);
  db.prepare('INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)').run('one',null,null,null,'active',0,now-200,now-200,now-9000,null,null,null,null);
  const start={...prompt('one',now-900,'old'),cwd:'C:\\temp\\Example',content:'<system-reminder>隐私前缀不显示</system-reminder><user_query>样例回归</user_query>'};
  delete start.providerData;
  await append(root,'one',start,{type:'message',sessionId:'one',role:'assistant',id:'step',parentId:start.id,content:'示例',timestamp:now-700},
    {type:'acp-terminal-state',parentId:'step',timestamp:now-500,stopReason:'cancelled'});
  const file=path.join(root,'projects','fixture','one.jsonl'), before=await fs.readFile(file);
  const [row]=await scan(root);
  assert.equal(row.title,'样例回归');assert.equal(row.folder,'Example');assert.equal(row.phase,'stopped');assert.deepEqual(await fs.readFile(file),before);
  await fs.appendFile(file,JSON.stringify(prompt('one',now-20,'partial')));
  assert.equal((await scan(root))[0].phase,'stopped');
});
test('Duplicate exact log IDs do not grant status evidence',async t=>{
  const {root,db}=await fixture(t), now=Date.now();db.exec(schema);
  db.prepare('INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)').run('one','演示',null,null,'working',1,now-100,now-100,now-9000,null,null,null,null);
  await append(root,'one',prompt('one',now-900),terminal('one',now-500,'end_turn'));
  await fs.copyFile(path.join(root,'projects','fixture','one.jsonl'),path.join(root,'projects','one.jsonl'));
  const [row]=await scan(root);assert.equal(row.phase,'unknown');assert.equal(row.readEvidence,null);
});
test('Persistent worker emits an isolated latest-turn update inside one second in simulation',async t=>{
  const {root,db}=await fixture(t), now=Date.now();db.exec(schema);
  db.prepare('INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)').run('one','演示',null,null,'working',0,now-100,now-100,now-9000,null,null,null,null);
  await append(root,'one',prompt('one',now-600));
  const w=new Worker(path.join(__dirname,'scan.cjs'),{workerData:{root,persistent:true}});
  t.after(()=>w.terminate());
  assert.deepEqual((await once(w,'message'))[0],{ready:true});
  async function send(id){const pending=once(w,'message');w.postMessage({id});return (await pending)[0];}
  const first=await send('initial');assert.equal(first.id,'initial');assert.equal(first.rows[0].phase,'running');
  const started=performance.now();
  await append(root,'one',terminal('one',now-50,'end_turn'));
  const after=await send('update');const ms=performance.now()-started;
  assert.equal(after.rows[0].phase,'completed');assert.equal(after.rows[0].historicalStatus,false);assert.ok(ms<1000,ms+' ms');
  t.diagnostic('synthetic persisted log to worker result: '+ms.toFixed(1)+' ms');
});
test('Read-only rescans observe group rename, move and deletion without stale cards',async t=>{
  const {root,db}=await fixture(t), now=Date.now();db.exec(schema);
  db.exec("INSERT INTO spaces VALUES ('space-a','Before','active',-1),('space-b','Destination','active',-1);");
  db.prepare('INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)').run('one','演示',null,null,'working',1,now-100,now-100,now-9000,null,null,'space-a',null);
  await append(root,'one',prompt('one',now-900));
  let [one]=await scan(root);assert.equal(one.group,'Before');assert.equal(one.groupKey,'space:space-a');
  db.exec("UPDATE spaces SET name='After' WHERE id='space-a'");
  [one]=await scan(root);assert.equal(one.group,'After');assert.equal(one.groupKey,'space:space-a');
  db.exec("UPDATE sessions SET space_id='space-b'");
  [one]=await scan(root);assert.equal(one.group,'Destination');assert.equal(one.groupKey,'space:space-b');
  db.exec("UPDATE sessions SET deleted_at=4000");
  assert.deepEqual(await scan(root),[]);
});
test('Log truncation never uses a possible old head prompt as adequate proof',async t=>{
  const {root,db}=await fixture(t), now=Date.now();db.exec(schema);
  db.prepare('INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)').run('one','演示',null,null,'completed',1,now-100,now-100,now-9000,null,null,null,null);
  await append(root,'one',prompt('one',now-900));
  const file=path.join(root,'projects','fixture','one.jsonl');
  await fs.appendFile(file,'x'.repeat(1200*1024)+'\n');
  await append(root,'one',terminal('one',now-300,'end_turn'));
  const [row]=await scan(root);assert.equal(row.phase,'unknown');assert.equal(row.readEvidence,null);
});
test('A different profile cannot supply terminal or revision evidence for a shared session ID',async t=>{
  const a=await fixture(t),b=await fixture(t), now=Date.now();
  for(const {db,root} of [a,b]){
    db.exec(schema);db.prepare('INSERT INTO sessions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)').run('one','演示',null,null,'working',1,now-100,now-100,now-9000,null,null,null,null);
    await append(root,'one',prompt('one',now-500));
  }
  await append(a.root,'one',terminal('one',now-300,'end_turn'));
  const [[aa],[bb]]=await Promise.all([scan(a.root),scan(b.root)]);
  assert.equal(aa.phase,'completed');assert.equal(bb.phase,'running');assert.notEqual(aa.readEvidence,bb.readEvidence);
});

test('credits require exact per-session charge objects; preserve known zero and reject token-only and malformed data',async t=>{
  const {root,db}=await fixture(t), now=Date.now();db.exec(schema+" CREATE TABLE session_usage(session_id TEXT PRIMARY KEY, used INTEGER NOT NULL, size INTEGER NOT NULL, updated_at INTEGER NOT NULL, credit_json TEXT);");
  const entries=[
    ['credit-a','{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":0.125,"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb":4.5}',4.625],
    ['credit-b','{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":0}',0],
    ['credit-c','{}',null], ['credit-d',null,null],
    ['credit-e','{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":true}',null],
    ['credit-f','{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":-1}',null],
    ['credit-g','{"not-a-charge":3}',null],
    ['credit-h','{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":"3"}',null],
    ['credit-i','{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":1,"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":2}',null],
    ['credit-j','{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":1e999}',null],
    ['credit-k','[]',null], ['credit-l','{"broken"',null],
    ['credit-m','{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":1}',null],
    ['credit-n',undefined,null]
  ];
  for(const [id,raw] of entries){
    db.prepare('INSERT INTO sessions(id,title,created_at) VALUES(?,?,?)').run(id,id,now);
    if(raw!==undefined)db.prepare('INSERT INTO session_usage VALUES(?,?,?,?,?)').run(id==='credit-m'?id.toUpperCase():id,123456,456,now,raw);
  }
  const scanner=require("./core.cjs").createScanner();
  const initial=await scanner(root);
  for(const [id,,expected] of entries)assert.equal(initial.find(r=>r.id===id).credits,expected,id);
  db.prepare('UPDATE session_usage SET credit_json=? WHERE session_id=?').run('{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa":0.625}','credit-a');
  assert.equal((await scanner(root)).find(r=>r.id==='credit-a').credits,0.625);
});
