'use strict';
const fs=require('node:fs/promises'), path=require('node:path'), os=require('node:os');
const {createReadStream}=require('node:fs');
const {createHash}=require('node:crypto');
const {execFile,spawn}=require('node:child_process');
const run=require('node:util').promisify(execFile);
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
let busy=false;
async function openDefault({root,sources,id,platform=process.platform,home=os.homedir(),probeOnly=false}){
 if(platform!=='win32'||!eligible(root,sources,id,home))return 'SCOPE';
 if(busy)return 'IN_FLIGHT';
 busy=true;
 try{
  const installation=path.join(home,'AppData','Local','Programs','WorkBuddy');
  const launcher=path.join(installation,'WorkBuddy.exe');
  const appExe=path.join(installation,'versions','5.12.3','WorkBuddy-app.exe');
  const profile=path.join(root,'app');
  const bundle=path.join(path.dirname(appExe),'resources','app.asar');
  const versions=await fs.readdir(path.join(installation,'versions'),{withFileTypes:true});
  if(versions.filter(x=>x.isDirectory()||x.isSymbolicLink()).map(x=>x.name).join(',')!=='5.12.3')return 'INSTALL';
  const paths=[root,profile,launcher,appExe,bundle];
  const real=await Promise.all(paths.map(f=>fs.realpath(f)));
  if(real.some((x,i)=>norm(x)!==norm(paths[i])))return 'INSTALL';
  const [l,a,b]=await Promise.all([digest(launcher),digest(appExe),digest(bundle)]);
  if(l!==launcherHash||a!==appHash||b!==asarHash)return 'INSTALL';
  const sys=process.env.SystemRoot;
  if(!sys||!path.isAbsolute(sys))return 'PROBE';
  const ps=path.join(sys,'System32','WindowsPowerShell','v1.0','powershell.exe');
  const seen=await run(ps,['-NoLogo','-NoProfile','-NonInteractive','-Command',windowProbe],{windowsHide:true,timeout:4500,maxBuffer:4096});
  if(norm(seen.stdout.trim())!==norm(appExe))return 'INSTALL';
  if(probeOnly)return 'READY';
  const env={...process.env};for(const k of Object.keys(env))if(/^(WORKBUDDY_|CODEBUDDY_|ELECTRON_)/i.test(k))delete env[k];
  Object.assign(env,{WORKBUDDY_CONFIG_DIR:root,WORKBUDDY_USER_DATA_DIR:profile,CODEBUDDY_CONFIG_DIR:root});
  return await new Promise(resolve=>{
   const child=spawn(launcher,['workbuddy://chat/'+id.toLowerCase()],{cwd:installation,env,stdio:'ignore',windowsHide:true});
   child.once('error',()=>resolve('PROBE'));child.once('spawn',()=>{child.unref();resolve('DISPATCHED');});
  });
 }catch(error){return error.code===3?'NO_WINDOW':error.code===4?'MULTIPLE':error.code==='ENOENT'?'INSTALL':'PROBE';}finally{busy=false;}
}
module.exports={openDefault,eligible,windowProbe};