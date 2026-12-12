'use strict';
// Verify the archive bytes on disk, not Electron's virtual ASAR directory.
const disk=process.versions.electron?require('original-fs'):require('node:fs');
const fs=disk.promises,path=require('node:path'),os=require('node:os');
const {createReadStream}=disk;
const {createHash}=require('node:crypto');
const {spawn}=require('node:child_process');
const UUID=/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
const launcherHash='1c3ad486df820ca70e896f8a0a29ffbcd31abf15df0700b559dd2e643c4e460a';
const asarHash='8c2d0f605073d1c3bff211cb5df86cbbd257f0954f81ac6665f5c60f49c4301e';
const appHash='4596b1af23c30a8c86c9b1bd7175bc4653326f7fe5a48965a2baa37cc2883d9d';
const norm=x=>path.normalize(x).toLowerCase();
async function digest(p){const h=createHash('sha256');for await(const b of createReadStream(p))h.update(b);return h.digest('hex');}
function eligible(root,sources,id,home){
 return typeof id==='string'&&UUID.test(id)&&sources.length===1&&sources[0].manual===false&&norm(sources[0].root)===norm(root)&&norm(root)===norm(path.join(home,'.workbuddy'));
}
const windowProbe=[
 "$sessionId=[System.Diagnostics.Process]::GetCurrentProcess().SessionId",
 "$matches=@(Get-Process -Name 'WorkBuddy-app' -ErrorAction SilentlyContinue|Where-Object {$_.SessionId -eq $sessionId -and $_.MainWindowHandle -ne [IntPtr]::Zero})",
 "if($matches.Count -eq 0){exit 3}",
 "if($matches.Count -ne 1){exit 4}",
 "if(!$matches[0].Path){exit 5}",
 "[Console]::OutputEncoding=[Text.Encoding]::UTF8",
 "$matches[0].Path"
].join(';');
const probeLoop=[
  "$ErrorActionPreference='Stop'",
  "[Console]::OutputEncoding=New-Object System.Text.UTF8Encoding($false)",
  "$sessionId=[System.Diagnostics.Process]::GetCurrentProcess().SessionId",
  "while($null -ne ($request=[Console]::ReadLine())){",
  " if($request -notmatch '^[0-9]+$'){break}",
  " try{",
  "  $matches=@(Get-Process -Name 'WorkBuddy-app' -ErrorAction SilentlyContinue|Where-Object {$_.SessionId -eq $sessionId -and $_.MainWindowHandle -ne [IntPtr]::Zero})",
  "  $code='READY';$exe=''",
  "  if($matches.Count -eq 0){$code='NO_WINDOW'}",
  "  elseif($matches.Count -ne 1){$code='MULTIPLE'}",
  "  elseif(!$matches[0].Path){$code='PROBE'}",
  "  else{$exe=$matches[0].Path}",
  "  $response=@{id=$request;code=$code;exe=$exe}|ConvertTo-Json -Compress",
  " }catch{$response=@{id=$request;code='PROBE';exe=''}|ConvertTo-Json -Compress}",
  " [Console]::WriteLine($response)",
  "}",
].join('\n');
function makeWindowProbe(){
  let worker=null,pending=null,serial=0,lines=null;
  function stop(){
    const child=worker;worker=null;
    if(lines){lines.close();lines=null;}
    if(pending){const p=pending;pending=null;clearTimeout(p.timer);p.resolve({code:'PROBE'});}
    if(child)child.kill();
  }
  function start(){
    if(worker)return true;
    const sys=process.env.SystemRoot;
    if(process.platform!=='win32'||!sys||!path.isAbsolute(sys))return false;
    const exe=path.join(sys,'System32','WindowsPowerShell','v1.0','powershell.exe');
    const child=spawn(exe,['-NoLogo','-NoProfile','-NonInteractive','-EncodedCommand',Buffer.from(probeLoop,'utf16le').toString('base64')],{windowsHide:true,stdio:['pipe','pipe','ignore']});
    worker=child;
    child.once('exit',()=>{if(worker===child)stop();});
    child.once('error',()=>{if(worker===child)stop();});
    child.stdin.on('error',()=>{if(worker===child)stop();});
    lines=require('node:readline').createInterface({input:child.stdout,crlfDelay:Infinity});
    lines.on('line',line=>{
      if(worker!==child)return;
      try{
        const out=JSON.parse(line);
        if(!pending||out.id!==pending.id||!['READY','NO_WINDOW','MULTIPLE','PROBE'].includes(out.code)
          ||typeof out.exe!=='string'||out.exe.length>4096
          ||(out.code==='READY'&&!path.isAbsolute(out.exe)))return stop();
        const p=pending;pending=null;clearTimeout(p.timer);p.resolve(out);
      }catch{stop();}
    });
    return true;
  }
  function query(){
    if(pending||!start())return Promise.resolve({code:'PROBE'});
    return new Promise(resolve=>{
      const id=String(++serial);
      pending={id,resolve,timer:setTimeout(stop,4500)};
      worker.stdin.write(id+'\n');
    });
  }
  return {start,query,stop};
}
function signature(s){
  return [s.dev,s.ino,s.size,s.mtimeNs,s.ctimeNs,s.birthtimeNs].join(':');
}
// On Windows ctime tracks changes to file metadata, even when mtime is restored.
// Retain only a computed digest whose file identity and stamps remained stable.
function makeDigestCache(readDigest=digest){
  const entries=new Map();
  async function verify(file,expected){
    const before=await fs.stat(file,{bigint:true});
    if(!before.isFile())return false;
    const stamp=signature(before);
    const entry=entries.get(file);
    if(before.ino!==0n&&entry?.stamp===stamp&&entry.hash===expected)return true;
    entries.delete(file);
    const hash=await readDigest(file);
    const after=await fs.stat(file,{bigint:true});
    if(!after.isFile()||signature(after)!==stamp||hash!==expected)return false;
    if(after.ino!==0n)entries.set(file,{stamp,hash});
    return true;
  }
  return {verify,clear:()=>entries.clear()};
}
const liveProbe=makeWindowProbe(), trusted=makeDigestCache();
async function inspectInstall(root,home){
  const installation=path.join(home,'AppData','Local','Programs','WorkBuddy');
  const launcher=path.join(installation,'WorkBuddy.exe');
  const appExe=path.join(installation,'versions','5.12.3','WorkBuddy-app.exe');
  const profile=path.join(root,'app');
  const bundle=path.join(path.dirname(appExe),'resources','app.asar');
  const versions=await fs.readdir(path.join(installation,'versions'),{withFileTypes:true});
  if(versions.filter(x=>x.isDirectory()||x.isSymbolicLink()).map(x=>x.name).join(',')!=='5.12.3')return null;
  const paths=[root,profile,launcher,appExe,bundle];
  const real=await Promise.all(paths.map(f=>fs.realpath(f)));
  if(real.some((x,i)=>norm(x)!==norm(paths[i])))return null;
  return {installation,launcher,appExe,profile,bundle};
}
function verifyInstall({launcher,appExe,bundle}){
  return Promise.all([trusted.verify(launcher,launcherHash),trusted.verify(appExe,appHash),trusted.verify(bundle,asarHash)])
    .then(results=>results.every(Boolean));
}
function warmDefault(sources,home=os.homedir(),prime=false){
  const root=path.join(home,'.workbuddy');
  if(!eligible(root,sources,'00000000-0000-0000-0000-000000000000',home)){
    liveProbe.stop();trusted.clear();return;
  }
  if(!liveProbe.start()||!prime)return;
  // Load the first native query and hash unchanged files before enabling cards.
  // Results are not trusted on their own: every open checks current stamps and a fresh window.
  return Promise.allSettled([liveProbe.query(),inspectInstall(root,home).then(inst=>inst&&verifyInstall(inst))]);
}
function closeDefault(){liveProbe.stop();trusted.clear();}

let busy=false;
async function openDefault({root,sources,id,platform=process.platform,home=os.homedir(),probeOnly=false}){
 if(platform!=='win32'||!eligible(root,sources,id,home))return 'SCOPE';
 if(busy)return 'IN_FLIGHT';
 busy=true;
 try{
  const inst=await inspectInstall(root,home);
  if(!inst)return 'INSTALL';
  const {appExe,profile}=inst;
  const [seen,verified]=await Promise.all([liveProbe.query(),verifyInstall(inst)]);
  if(!verified)return 'INSTALL';
  if(seen.code!=='READY')return seen.code;
  if(norm(seen.exe)!==norm(appExe))return 'INSTALL';
  if(probeOnly)return 'READY';
  const env={...process.env};for(const k of Object.keys(env))if(/^(WORKBUDDY_|CODEBUDDY_|ELECTRON_)/i.test(k))delete env[k];
  Object.assign(env,{WORKBUDDY_CONFIG_DIR:root,WORKBUDDY_USER_DATA_DIR:profile,CODEBUDDY_CONFIG_DIR:root});
  return await new Promise(resolve=>{
   // Send the same URL argument to the verified executable behind the running window.
   const child=spawn(appExe,['workbuddy://chat/'+id.toLowerCase()],{cwd:path.dirname(appExe),env,stdio:'ignore',windowsHide:true});
   child.once('error',()=>resolve('PROBE'));child.once('spawn',()=>{child.unref();resolve('DISPATCHED');});
  });
 }catch(error){return error.code===3?'NO_WINDOW':error.code===4?'MULTIPLE':error.code==='ENOENT'?'INSTALL':'PROBE';}finally{busy=false;}
}
module.exports={openDefault,eligible,windowProbe,makeWindowProbe,makeDigestCache,warmDefault,closeDefault};
