'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const {trayMenu,coalescer}=require('./shell.cjs');
const wait=ms=>new Promise(resolve=>setTimeout(resolve,ms));
test('tray commands open the board or settings, share theme and scheduled preferences, and quit',()=>{
 const calls=[];const action=(command)=>(argument)=>calls.push([command,argument]);
 const entries=trayMenu({theme:'dark',showScheduled:true},{show:action('show'),settings:action('settings'),schedules:action('schedules'),theme:action('theme'),quit:action('quit')});
 assert.deepEqual(entries.map(x=>x.label),['打开 BuddyDesk','设置…','显示定时任务会话','主题',undefined,'退出 BuddyDesk']);
 assert.equal(entries[2].checked,true);assert.deepEqual(entries[3].submenu.map(x=>x.checked),[false,false,true]);
 entries[0].click();entries[1].click();entries[2].click({checked:false});entries[3].submenu[1].click();entries[5].click();
 assert.deepEqual(calls,[['show',undefined],['settings',undefined],['schedules',false],['theme','light'],['quit',undefined]]);
});
test('file events are coalesced and a continuous write stream still emits updates',async()=>{
 let count=0;const c=coalescer(()=>count++,{wait:12,maxWait:30});
 for(let i=0;i<16;i++){c.push();await wait(4);}
 await wait(25);assert.ok(count>=2&&count<=4);
 c.push();c.cancel();const prev=count;await wait(25);assert.equal(count,prev);
});
