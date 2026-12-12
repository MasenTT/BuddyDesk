'use strict';
const assert=require('node:assert/strict');
const test=require('node:test');
const path=require('node:path');
const {execFileSync}=require('node:child_process');
const {openDefault,eligible,windowProbe}=require('./windows-default-route.cjs');
const home=path.resolve('test-home');
const root=path.join(home,'.workbuddy');
const id='11111111-1111-1111-1111-111111111111';
const sources=[{root,manual:false}];
test('default-route guard allows only an explicit default automatic source and a UUID',async()=>{
  assert.equal(eligible(root,sources,id,home),true);
  assert.equal(eligible(root,[],id,home),false);
  assert.equal(eligible(root,[...sources,...sources],id,home),false);
  assert.equal(eligible(root,[{root,manual:true}],id,home),false);
  const other=path.join(home,'.workbuddy-side');
  assert.equal(eligible(other,[{root:other,manual:false}],id,home),false);
  assert.equal(eligible(root,sources,'invalid',home),false);
  assert.equal(await openDefault({root,sources,id,home,platform:'darwin'}),'SCOPE');
});
test('the exact Windows process probe parses as PowerShell', {skip:process.platform!=='win32'},()=>{
  const ps=path.join(process.env.SystemRoot,'System32','WindowsPowerShell','v1.0','powershell.exe');
  const encoded=Buffer.from(windowProbe,'utf16le').toString('base64');
  const parse="$s=[Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('"+encoded+"'));$t=$null;$e=$null;[void][System.Management.Automation.Language.Parser]::ParseInput($s,[ref]$t,[ref]$e);if($e.Count){exit 1};if($s -notmatch 'exit 3' -or $s -notmatch 'exit 4'){exit 2}";
  execFileSync(ps,['-NoLogo','-NoProfile','-NonInteractive','-Command',parse],{windowsHide:true,timeout:30000});
});
test('the warm probe answers each live request and can restart',{skip:process.platform!=='win32'},async()=>{
  const {makeWindowProbe}=require('./windows-default-route.cjs');
  const known=['READY','NO_WINDOW','MULTIPLE'];
  const probe=makeWindowProbe();
  try {
    assert.equal(probe.start(),true);
    for(let i=0;i<6;i++)assert.ok(known.includes((await probe.query()).code));
    probe.stop();
    assert.ok(known.includes((await probe.query()).code));
  } finally { probe.stop(); }
});
test('digest cache rejects changed and replaced files and unstable reads',async()=>{
  const {makeDigestCache}=require('./windows-default-route.cjs');
  const fs=require('node:fs/promises'), os=require('node:os'), crypto=require('node:crypto');
  const tmp=await fs.mkdtemp(path.join(os.tmpdir(),'buddydesk-digest-'));
  const f=path.join(tmp,'sample'), hash=b=>crypto.createHash('sha256').update(b).digest('hex');
  let reads=0;
  const cache=makeDigestCache(async file=>{reads++;return hash(await fs.readFile(file));});
  try {
    await fs.writeFile(f,'original');
    assert.equal(await cache.verify(f,hash('original')),true);
    assert.equal(await cache.verify(f,hash('original')),true);
    const stat=await fs.stat(f,{bigint:true});
    if(stat.ino!==0n)assert.equal(reads,1);
    await fs.writeFile(f,'bad-data');
    await fs.utimes(f,stat.atime,stat.mtime);
    assert.equal(await cache.verify(f,hash('original')),false);
    await fs.unlink(f);
    await fs.writeFile(f,'original');
    assert.equal(await cache.verify(f,hash('original')),true);
    const unstable=makeDigestCache(async file=>{const b=await fs.readFile(file); await fs.writeFile(file,'different size'); return hash(b);});
    assert.equal(await unstable.verify(f,hash('original')),false);
  } finally {await fs.rm(tmp,{recursive:true,force:true});}
});
