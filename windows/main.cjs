'use strict';
const {app,BrowserWindow,ipcMain,dialog,session,Menu,Tray,nativeImage,clipboard}=require('electron');
const {watch}=require('node:fs');
const fs=require('node:fs/promises');
const smoke=require('./ci-smoke.cjs');
const path=require('node:path');
const {randomUUID,createHash}=require('node:crypto');
const {Worker}=require('node:worker_threads');
const {pathToFileURL}=require('node:url');
const core=require('./core.cjs');
const {trayMenu,coalescer,THEMES}=require('./shell.cjs');
const routing=require('./route.cjs').createRouter();
const defaultRoute=require('./windows-default-route.cjs');
const ci=smoke.prepare(app,process.argv);
const demoOnly=Boolean(ci)||process.argv.includes('--demo-only');
let window, tray, quitting=false, sources=[], profileNames={}, configState={theme:'system',showScheduled:true};
const watchRoots=new Map(), readers=new Map();
let requestId=0;
const html=pathToFileURL(path.join(__dirname,'index.html')).href;
const publicSources=()=>sources.map(({id,label,manual,root})=>({id,label,manual,root}));
const settings=()=>path.join(app.getPath('userData'),'sources.json');
const appImage=()=>nativeImage.createFromPath(path.join(__dirname,'assets','app-icon.png'));
const fold=p=>path.normalize(p).toLowerCase();
const nested=(a,b)=>a===b||a.startsWith(b+path.sep)||b.startsWith(a+path.sep);
const isOp=app.requestSingleInstanceLock();
async function save() {
  const temp=settings()+'.'+randomUUID()+'.tmp';
  try {
    await fs.writeFile(temp,JSON.stringify({sources:sources.filter(x=>x.manual),names:profileNames},null,2),{mode:0o600});
    await fs.rename(temp,settings());
  } finally { await fs.rm(temp,{force:true}).catch(()=>{}); }
}
async function loadSources() {
  if(demoOnly)return;
  let stored=[];try{
    const raw=JSON.parse(await fs.readFile(settings(),'utf8'));
    stored=Array.isArray(raw)?raw:(Array.isArray(raw?.sources)?raw.sources:[]);
    if(raw?.names&&typeof raw.names==='object')profileNames=Object.assign(Object.create(null),raw.names);
  }catch{}
  for(const s of stored) if(s?.manual===true && typeof s.root==='string' && path.isAbsolute(s.root)&&typeof s.id==='string'&&/^[\da-f-]{36}$/i.test(s.id)&&typeof s.label==='string'&&!sources.some(x=>nested(fold(x.root),fold(s.root))))sources.push(s);
  for(const s of await core.discover(core.userHome,process.env.LOCALAPPDATA,process.env.APPDATA)) {
    if(sources.some(x=>nested(fold(x.root),fold(s.root))))continue;
    const id='auto-'+createHash('sha256').update(fold(s.root)).digest('hex').slice(0,18);
    sources.push({...s,id,label:typeof profileNames[id]==='string'?profileNames[id]:s.label,manual:false});
  }
  sources.sort((a,b)=>Number(a.manual)-Number(b.manual));
}
function send(_event,...args) { if(window&&!window.isDestroyed())window.webContents.send(_event,...args); }
function refreshWatches() {
  if(demoOnly)return;
  defaultRoute.warmDefault(publicSources());
  const live=new Set(sources.map(x=>x.id));
  for(const [id,entry] of watchRoots)if(!live.has(id)){entry.close();watchRoots.delete(id);}
  for(const src of sources){
    if(watchRoots.has(src.id))continue;
    const signal=coalescer(()=>send('source-changed',src.id));
    const watchers=[];
    function start(dir,recursive,pattern) {
      try {
        const w=watch(dir,{persistent:false,recursive},(_event,name)=>{if(!name||pattern.test(String(name)))signal.push();});
        w.on('error',()=>w.close());watchers.push(w);
      } catch{}
    }
    start(src.root,false,/^(?:workbuddy\.db(?:-wal|-journal|-shm)?|projects)$/i);
    start(path.join(src.root,'projects'),true,/\.jsonl$/i);
    let lastStamp='';
    const interval=setInterval(async()=>{
      const parts=await Promise.all(['workbuddy.db','workbuddy.db-wal','workbuddy.db-journal','projects'].map(x=>fs.stat(path.join(src.root,x),{bigint:true}).then(s=>[s.ino,s.size,s.mtimeNs].join(':')).catch(()=>'-')));
      const str=parts.join('|');
      if(lastStamp&&str!==lastStamp)signal.push();
      lastStamp=str;
    },700);interval.unref?.();
    watchRoots.set(src.id,{close(){signal.cancel();clearInterval(interval);for(const w of watchers)w.close();}});
  }
}
function readerFor(src) {
  if(readers.has(src.id))return readers.get(src.id);
  const worker=new Worker(path.join(__dirname,'scan.cjs'),{workerData:{root:src.root,persistent:true}});
  const pending=new Map();
  let closed=false;
  const state={worker,pending,close(){
    if(closed)return;closed=true;
    if(readers.get(src.id)===state)readers.delete(src.id);
    if(!pending.size)worker.terminate().catch(()=>{});
  }};
  const finish=(id,result)=>{
    const entry=pending.get(id); if(!entry)return;
    pending.delete(id);clearTimeout(entry.timeout);entry.resolve(result);
    if(closed&&!pending.size)worker.terminate().catch(()=>{});
  };
  const fail=()=>{state.close();for(const id of pending.keys())finish(id,{error:'READ'});};
  worker.on('message',r=>{if(r&&Object.hasOwn(r,'id'))finish(r.id,r);});
  worker.once('error',fail);worker.once('exit',fail);
  readers.set(src.id,state);
  return state;
}
function runScan(src) {
  try {
    const state=readerFor(src), id=++requestId;
    if(state.pending.size>=3)return Promise.resolve({error:'SOURCE_BUSY_OR_LARGE'});
    return new Promise(resolve=>{
      const timeout=setTimeout(()=>resolve({error:'TIMEOUT'}),9500);
      state.pending.set(id,{resolve,timeout});state.worker.postMessage({id});
    });
  } catch {return Promise.resolve({error:'READ'});}
}
function handle(name,fn) {
  ipcMain.handle(name,(e,...args)=>{if(e.sender!==window?.webContents||e.senderFrame?.url!==html)throw new Error('Invalid sender');return fn(...args);});
}
function show(){if(window&&!window.isDestroyed()){if(window.isMinimized())window.restore();window.show();window.focus();}}
function updateTray(){
  if(!tray)return;
  tray.setContextMenu(Menu.buildFromTemplate(trayMenu(configState,{
    show,settings:()=>{show();send('tray-action','settings');},
    schedules:checked=>{configState.showScheduled=checked;send('tray-action','schedules',checked);updateTray();},
    theme:theme=>{configState.theme=theme;send('tray-action','theme',theme);updateTray();},
    quit:()=>{quitting=true;app.quit();}
  })));
}
function trayInit(){
  if(process.platform!=='win32')return;
  try{tray=new Tray(path.join(__dirname,'assets','tray.ico'));tray.setToolTip('BuddyDesk');tray.on('click',show);updateTray();}
  catch{tray?.destroy();tray=null;}
}
if(!isOp)app.quit();
else{
  app.on('second-instance',show);
  app.on('activate',show);
  app.whenReady().then(async()=>{
  await loadSources();
  await defaultRoute.warmDefault(publicSources(),undefined,true);
  session.defaultSession.setPermissionRequestHandler((_wc,_p,callback)=>callback(false));
  session.defaultSession.setPermissionCheckHandler(()=>false);
  Menu.setApplicationMenu(null);
  handle('sources',publicSources);
  handle('add-source',async()=>{
    if(demoOnly)return {error:'此模式仅运行模拟数据。'};
    const result=await dialog.showOpenDialog(window,{title:'选择包含 workbuddy.db 与 projects 的目录',properties:['openDirectory']});
    if(result.canceled)return {};
    let root;try{root=await core.inspect(result.filePaths[0]);}catch{return {error:'目录不可读，或不是兼容的 WorkBuddy 数据目录。'};}
    if(sources.some(s=>nested(fold(s.root),fold(root))))return {error:'该目录与现有实例重复或互相包含。'};
    const item={id:randomUUID(),root,manual:true,label:'自定义 · '+path.basename(root)};
    const probe=await runScan(item);
    if(probe.error){readers.get(item.id)?.close();return {error:'数据暂不可读，或不是兼容的 WorkBuddy 数据目录。'};}
    sources.push(item);try{await save();}catch{sources=sources.filter(s=>s!==item);readers.get(item.id)?.close();return {error:'无法保存数据源设置。'};}
    refreshWatches();return {sources:publicSources(),id:item.id};
  });
  handle('rename-source',async(id,label)=>{
    const src=sources.find(x=>x.id===id);
    const name=typeof label==='string'?label.trim().replace(/[\u0000-\u001f\u007f]/g,'').slice(0,28):'';
    if(!src||!name)return {error:'请输入有效的实例名称。'};
    const old=src.label, prior=profileNames[id];src.label=name;
    if(!src.manual)profileNames[id]=name;
    try{await save();}catch{src.label=old;if(prior===undefined)delete profileNames[id];else profileNames[id]=prior;return {error:'无法保存实例名称。'};}
    return {sources:publicSources()};
  });
  handle('remove-source',async id=>{
    if(typeof id!=='string'||!sources.some(x=>x.id===id&&x.manual))return {};
    const before=sources;sources=sources.filter(x=>x.id!==id);
    try{await save();}catch{sources=before;return {error:'无法保存数据源设置。'};}
    refreshWatches();readers.get(id)?.close();return {sources:publicSources()};
  });
  handle('scan',id=>{
    if(typeof id!=='string')return {error:'READ'};
    if(id==='demo-a'||id==='demo-b')return {rows:core.demo(Date.now(),id==='demo-a'?0:1)};
    const src=sources.find(x=>x.id===id);
    return src?runScan(src):{error:'READ'};
  });
  async function routeRow(id,sid){
    const src=sources.find(x=>x.id===id);
    if(demoOnly||!src||typeof sid!=='string'||sid.length>120)return null;
    const checked=await runScan(src);
    const row=checked.error?null:checked.rows.find(x=>x.id===sid);
    return row?{src,row}:null;
  }
  handle('copy-session-title',async(id,sid)=>{
    const target=await routeRow(id,sid);
    const title=target?.row.title;
    if(typeof title!=='string'||!title.trim()||title.length>4096)return {ok:false};
    clipboard.writeText(title);
    return {ok:true};
  });
  handle('open-session',async(id,sid)=>{
    if(id==='demo-a'||id==='demo-b')return {ok:false,code:'demo',message:'演示模式不会打开 WorkBuddy。'};
    const match=await routeRow(id,sid);
    if(!match)return {ok:false,code:'stale',message:'会话已删除或暂时无法核对，不会尝试跳转。'};
    const verified=await routing.open({sourceRoot:match.src.root,sessionId:sid});
    if(verified.code==='UNAVAILABLE'){
      const reason=await defaultRoute.openDefault({root:match.src.root,sources:publicSources(),id:sid});
      if(reason==='DISPATCHED')return {ok:false,code:'dispatched'};
      return {...verified,reason};
    }
    return verified;
  });
  handle('tray-state',state=>{
    if(state&&Object.hasOwn(THEMES,state.theme)&&typeof state.showScheduled==='boolean'){configState={theme:state.theme,showScheduled:state.showScheduled};updateTray();}
  });
  window=new BrowserWindow({width:1160,height:780,minWidth:640,minHeight:510,title:'BuddyDesk · Windows',icon:appImage(),
    show:false,backgroundColor:'#f1f4f7',webPreferences:{preload:path.join(__dirname,'preload.cjs'),contextIsolation:true,sandbox:true,nodeIntegration:false,webSecurity:true,backgroundThrottling:!ci}});
  window.webContents.setWindowOpenHandler(()=>({action:'deny'}));
  window.webContents.on('will-navigate',e=>e.preventDefault());
  window.webContents.on('will-attach-webview',e=>e.preventDefault());
  window.on('close',e=>{if(tray&&!quitting){e.preventDefault();window.hide();}});
  trayInit();refreshWatches();
  await window.loadFile('index.html');
  if(!ci)show();
  if(ci) {
    let trayRoundtrip=null;
    if(process.argv.includes('--ci-tray-roundtrip')){
      if(!tray||tray.isDestroyed())throw new Error('Tray is not available');
      const before=window.getNativeWindowHandle().toString('hex');
      const delay=()=>new Promise(r=>setTimeout(r,50));
      async function waitFor(check){for(let i=0;i<24;i++){if(check())return true;await delay();}return false;}
      window.show();
      await delay();
      if(!window.isVisible())window.showInactive();
      if(!(await waitFor(()=>window.isVisible())))throw new Error('Window did not begin shown');
      window.close();
      if(!(await waitFor(()=>!window.isDestroyed()&&!window.isVisible()&&!tray.isDestroyed())))throw new Error('Close did not preserve a hidden window and tray');
      tray.emit('click');
      if(!(await waitFor(()=>window.isVisible()))||window.getNativeWindowHandle().toString('hex')!==before)throw new Error('Tray listener did not restore the same window');
      window.hide();
      trayRoundtrip={closeKeepsAlive:true,trayCallbackRestoresSameWindow:true,shellIconClickTested:false};
    }
    await smoke.finish(app,window,ci,{trayCreated:Boolean(tray),sourceCount:sources.length,trayRoundtrip});
  }
  }).catch(error=>ci?smoke.failed(app,ci,error):app.exit(1));
}
app.on('before-quit',()=>{quitting=true;defaultRoute.closeDefault();tray?.destroy();tray=null;for(const e of watchRoots.values())e.close();watchRoots.clear();for(const r of readers.values())r.close();});
app.on('window-all-closed',()=>{if(!tray)app.quit();});
