'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {JSDOM}=require('jsdom');
const {demo}=require('./core.cjs');
const wait=ms=>new Promise(resolve=>setTimeout(resolve,ms));
const asset=f=>fs.readFileSync(path.join(__dirname,f),'utf8');
const DAY=86400000;
const base=()=>({id:'one',group:'模拟分组',groupKey:'space:test',groupKnown:true,folder:'测试目录',phase:'completed',title:'模拟会话',time:Date.now()-1500,schedule:false,unread:false,nativeUnread:0,readEvidence:'revision-A'});
async function setup(t, opt={}){
 const dom=new JSDOM(asset('index.html'),{url:'https://buddydesk-simulation.invalid/',runScripts:'outside-only',pretendToBeVisual:true});
 t.after(()=>dom.window.close());
 const {window:w}=dom;
 const doc=w.document;
 w.matchMedia=()=>({matches:false,addEventListener(){},removeEventListener(){}});
 for(const m of [['showModal',function(){this.setAttribute('open','');}],['close',function(){this.removeAttribute('open');this.dispatchEvent(new w.Event('close'));}]]){
   if(typeof w.HTMLDialogElement.prototype[m[0]]!=='function')w.HTMLDialogElement.prototype[m[0]]=m[1];
 }
 const state={sources:opt.sources||[],replies:opt.replies||{},opened:[],trayStates:[]};
 w.buddy={
   sources:async()=>state.sources,
   scan:async id=>({rows:id.startsWith('demo-')?demo(Date.now(),id==='demo-a'?0:1):state.replies[id]||[]}),
   add:async()=>({id:'extra',sources:state.sources=[...state.sources,{id:'extra',label:'自定义实例',root:'C:\\WorkBuddyExtra',manual:true}]}),
   rename:async(id,label)=>({sources:state.sources=state.sources.map(s=>s.id===id?{...s,label}:s)}),
   remove:async id=>({sources:state.sources=state.sources.filter(s=>s.id!==id)}),
   open:async (id,sid)=>{state.opened.push({id,sid});return opt.openReply??{ok:!!opt.allowOpen,message:'模拟目标无法验证'};},
   copySessionTitle:async(id,sid)=>{state.copied={id,sid};return {ok:true};},
   trayState:async x=>state.trayStates.push(x),
   onTray:x=>state.trayAction=x,
   onChange:x=>state.change=x
 };
 w.eval(asset('roles.js'));w.eval(asset('renderer.js'));await ready(()=>doc.querySelector('#instances button'));
 return {w,doc,state};
}
async function ready(check){
 for(let i=0;i<300;i++){const value=check();if(value)return value;await wait(5);}
 throw new Error('Missing simulated UI state');
}
function selected(doc){return doc.querySelector('.instance[aria-pressed="true"]');}
test('switches the full instance button, tracks totals, expands schedule sheet and uses shared tray preferences',async t=>{
 const {doc,state}=await setup(t);
 assert.match(selected(doc).textContent,/演示 A/);
 assert.equal(selected(doc).querySelectorAll('.stats').length,3);
 const second=doc.querySelectorAll('.instance')[1];
 second.querySelectorAll('.stats')[2].click();
 await ready(()=>selected(doc)?.textContent.includes('演示 B'));
 const schedule=await ready(()=>doc.querySelector('.stack-button'));
 schedule.click();assert.equal(doc.querySelector('#schedule-pop').open,true);
 assert.equal(doc.querySelectorAll('#schedule-items article').length,2);
 assert.deepEqual([...doc.querySelectorAll('#schedule-items .session-credits')].map(el=>el.textContent),['积分 120','积分 205']);
 assert.equal(doc.querySelector('#instances .session-credits'),null);
 doc.querySelector('#schedule-close').click();assert.equal(doc.querySelector('#schedule-pop').open,false);
 state.trayAction('schedules',false);assert.equal(doc.querySelector('.stack-button'),null);
 state.trayAction('theme','dark');assert.equal(doc.documentElement.dataset.theme,'dark');
 state.trayAction('settings');assert.ok(doc.querySelector('#config').open);
 assert.equal(state.trayStates.at(-1).showScheduled,false);
});
test('double-click picks a character for the whole group and sends no jump; single click uses one exact route',async t=>{
 const row=base(), source={id:'a',label:'实例 A'};
 const {w,doc,state}=await setup(t,{sources:[source],replies:{a:[row,{...row,id:'two',title:'同组'}]},allowOpen:true});
 const art=await ready(()=>doc.querySelector('.art-control'));
 art.dispatchEvent(new w.MouseEvent('click',{bubbles:true,detail:1}));
 art.dispatchEvent(new w.MouseEvent('click',{bubbles:true,detail:2}));
 art.dispatchEvent(new w.MouseEvent('dblclick',{bubbles:true,detail:2}));
 const picker=await ready(()=>doc.querySelector('.role-dialog[open]'));
 assert.equal(picker.querySelectorAll('.role-dialog-choice').length,144);
 const current=w.Roles.selected('a',row);
 const option=[...picker.querySelectorAll('.role-dialog-choice')].find(el=>el.dataset.role!==current);
 const next=option.dataset.role;
 option.click();[...picker.querySelectorAll('button')].find(x=>x.textContent==='应用角色').click();
 assert.equal(w.Roles.selected('a',row),next);
 assert.equal(w.Roles.selected('a',{...row,id:'two'}),next);
 await wait(550);assert.equal(state.opened.length,0);
 doc.querySelector('.art-control').dispatchEvent(new w.MouseEvent('click',{bubbles:true,detail:1}));
 await ready(()=>state.opened.length||null);
 assert.deepEqual(state.opened,[{id:'a',sid:'one'}]);
 assert.equal(doc.querySelector('#notice').hidden,true);
});
test('only confirms read after matching positive native evidence, never from a default zero',async t=>{
 const row=base(), source={id:'a',label:'实例 A'};
 const {doc,state}=await setup(t,{sources:[source],replies:{a:[{...row,title:'默认零'}]}});
 await ready(()=>doc.querySelector('article'));
 assert.equal(doc.querySelector('article .unread'),null);
 state.replies.a=[{...row,unread:true,nativeUnread:1}];state.change('a');
 await ready(()=>doc.querySelector('article .unread')?.textContent.includes('未读'));
 state.replies.a=[{...row,nativeUnread:0}];state.change('a');
 await ready(()=>doc.querySelector('article .unread')?.textContent.includes('已读'));
 state.replies.a=[{...row,time:Date.now()-DAY,readEvidence:'revision-B'}];state.change('a');
 await ready(()=>!doc.querySelector('article .unread'));
});
test('source settings can add, rename, and remove a custom profile without modifying anything external',async t=>{
 const {doc,state}=await setup(t,{sources:[{id:'a',label:'实例 A'}]});
 doc.querySelector('#settings').click();
 doc.querySelector('#add').click();
 await ready(()=>selected(doc)?.textContent.includes('自定义实例'));
 let line=[...doc.querySelectorAll('.source')].find(el=>el.textContent.includes('自定义实例'));
 [...line.querySelectorAll('button')].find(e=>e.textContent==='重命名').click();
 line.querySelector('input').value='项目实例';
 [...line.querySelectorAll('button')].find(e=>e.textContent==='保存').click();
 await ready(()=>selected(doc)?.textContent.includes('项目实例'));
 line=[...doc.querySelectorAll('.source')].find(el=>el.textContent.includes('项目实例'));
 [...line.querySelectorAll('button')].find(e=>e.textContent==='解除绑定').click();
 await ready(()=>selected(doc)?.textContent.includes('实例 A'));
 assert.equal(state.sources.length,1);
});

test('formats each card credit next to its timestamp and distinguishes zero from unknown',async t=>{
 const row=base(), source={id:'a',label:'实例 A'};
 const {doc}=await setup(t,{sources:[source],replies:{a:[{...row,credits:0},{...row,id:'two',credits:null},{...row,id:'three',credits:1250.1256},{...row,id:'four',credits:0.000001}]}});
 await ready(()=>doc.querySelectorAll('article').length===4);
 assert.deepEqual([...doc.querySelectorAll('article .session-meta .session-credits')].map(el=>el.textContent).sort(),['积分 —','积分 0','积分 1,250.1256','积分 <0.0001'].sort());
 assert.equal(doc.querySelector('#instances .session-credits'),null);
});
test('clicking an unavailable route shows its reason and allows explicitly copying the correct title',async t=>{
 const row=base(), source={id:'a',label:'实例 A'};
 const {doc,state}=await setup(t,{sources:[source],replies:{a:[row]},openReply:{ok:false,code:'UNAVAILABLE',reason:'NO_WINDOW'}});
 const card=await ready(()=>doc.querySelector('article .card-open'));
 card.click();
 const notice=await ready(()=>{const x=doc.querySelector('#notice');return !x.hidden&&x;});
 assert.match(notice.textContent,/找不到已打开的 WorkBuddy 主窗口/);
 const copy=[...notice.querySelectorAll('button')].find(b=>b.textContent==='复制会话名称');
 assert.ok(copy);
 assert.equal(state.copied,undefined);
 copy.click();
 await ready(()=>notice.textContent.includes('已复制'));
 assert.deepEqual(state.copied,{id:'a',sid:'one'});
});
