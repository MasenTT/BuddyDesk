'use strict';
const os=require('node:os');
const path=require('node:path');
const fs=require('node:fs');
const fsp=require('node:fs/promises');
function prepare(app,argv){
  if(!argv.includes('--ci-smoke'))return null;
  const dir=fs.mkdtempSync(path.join(os.tmpdir(),'buddydesk-ci-'));
  app.setPath('userData',dir);
  app.commandLine.appendSwitch('disable-gpu');
  return { report:process.env.BUDDYDESK_SMOKE_REPORT||path.join(dir,'smoke.json') };
}
async function failed(app,ci,error){
  try{await fsp.writeFile(ci.report,JSON.stringify({ok:false,platform:process.platform,arch:process.arch,error:String(error?.message||error)},null,2));}finally{app.exit(1);}
}
async function finish(app,window,ci,details){
  const exercises=await window.webContents.executeJavaScript('('+async function(){
    function requireResult(v,message){if(!v)throw new Error(message);}
    async function waitFor(probe){
      for(let i=0;i<80;i++){const found=probe();if(found)return found;await new Promise(r=>setTimeout(r,25));}
      throw new Error('Demo UI did not reach the expected state');
    }
    await waitFor(()=>document.querySelector('#board article'));
    requireResult(document.querySelectorAll('#instances .instance').length===2,'two demo instances');
    requireResult(document.querySelector('.badge')?.textContent.includes('0.6.25'),'visible version matches 0.6.25');
    const first=document.querySelector('#instances .instance[aria-pressed=true]');
    requireResult(first.textContent.includes('演示 A'),'demo A loaded');
    requireResult(!document.querySelector('#instances').textContent.includes('积分'),'instance tabs have no credit aggregate');
    const sessionCredits=[...document.querySelectorAll('#board .session-credits')].map(x=>x.textContent);
    requireResult(['积分 268','积分 0','积分 —'].every(x=>sessionCredits.includes(x)),'shows individual credits, explicit zero and missing');
    document.querySelectorAll('#instances .instance')[1].querySelector('.stats').click();
    await waitFor(()=>document.querySelector('#instances .instance[aria-pressed=true]')?.textContent.includes('演示 B'));
    const stack=await waitFor(()=>document.querySelector('.stack-button'));
    stack.click();
    requireResult(document.querySelector('#schedule-pop').open,'opens demo stack');
    requireResult(document.querySelectorAll('#schedule-items article').length===2,'two demo scheduled runs');
    const runCredits=[...document.querySelectorAll('#schedule-items .session-credits')].map(x=>x.textContent).sort();
    requireResult(runCredits.join(',')==='积分 120,积分 205','scheduled runs have independent credits');
    const fixture=document.createElement('div');
    fixture.className='grid';
    fixture.style.cssText='position:absolute;visibility:hidden;left:0;top:0;width:1100px';
    document.body.append(fixture);
    function measure(n,w){
      fixture.style.width=w+'px';
      fixture.replaceChildren(...Array.from({length:n},()=>{const c=document.createElement('article');c.className='card';return c;}));
      return [...fixture.children].map(c=>{const b=c.getBoundingClientRect();return {y:b.top,width:b.width};});
    }
    const one=measure(1,1100), many=measure(5,1100), two=measure(3,540), narrow=measure(1,200);
    const cardWidths=one[0].width===260&&many.every(x=>x.width===260)&&many[0].y===many[3].y&&many[4].y>many[0].y&&
      two[0].y===two[1].y&&two[2].y>two[0].y&&narrow[0].width===200;
    fixture.remove();
    requireResult(cardWidths,'card width stays consistent and wraps in narrow layouts');
    document.querySelector('#schedule-close').click();
    document.querySelector('#settings').click();
    const theme=document.querySelector('#theme');
    theme.value='dark';theme.dispatchEvent(new Event('change'));
    requireResult(document.documentElement.dataset.theme==='dark','changes theme');
    requireResult(JSON.parse(localStorage.getItem('board-settings')).theme==='dark','stores app preference');
    requireResult((await window.buddy.sources()).length===0,'no WorkBuddy sources accessed');
    requireResult((await window.buddy.open('demo-b','sample-0')).code==='demo','demo does not route');
    requireResult((await window.buddy.copySessionTitle('demo-b','sample-0')).ok===false,'demo cannot copy via real source lookup');
    showRouteHelp({id:'sample-0'},'demo-b','NO_WINDOW');
    const tip=document.querySelector('#notice');
    requireResult(!tip.hidden&&tip.querySelectorAll('button').length===2,'recovery provides copy and dismiss controls');
    tip.querySelectorAll('button')[1].click();
    requireResult(tip.hidden,'route recovery notice dismisses');
    return {instances:true,stack:true,storedTheme:true,sessionCredits:true,cardWidths,noWorkBuddy:true,routeHelp:true};
  }.toString()+')()');
  if(process.platform!=='win32'||process.arch!=='x64'||app.getVersion()!=='0.6.25'||details.sourceCount!==0)throw new Error('Unexpected runtime architecture or sources');
  await fsp.writeFile(ci.report,JSON.stringify({ok:true,platform:process.platform,arch:process.arch,electron:process.versions.electron,appVersion:app.getVersion(),...exercises,trayCreated:details.trayCreated,...(details.trayRoundtrip||{})},null,2));
  app.exit(0);
}
module.exports={prepare,finish,failed};
