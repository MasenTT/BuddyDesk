'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const {trayMenu,coalescer}=require('./shell.cjs');
test('tray commands open the board or settings, share theme and scheduled preferences, and quit',()=>{
 const calls=[];const action=(command)=>(argument)=>calls.push([command,argument]);
 const entries=trayMenu({theme:'dark',showScheduled:true},{show:action('show'),settings:action('settings'),schedules:action('schedules'),theme:action('theme'),quit:action('quit')});
 assert.deepEqual(entries.map(x=>x.label),['打开 BuddyDesk','设置…','显示定时任务会话','主题',undefined,'退出 BuddyDesk']);
 assert.equal(entries[2].checked,true);assert.deepEqual(entries[3].submenu.map(x=>x.checked),[false,false,true]);
 entries[0].click();entries[1].click();entries[2].click({checked:false});entries[3].submenu[1].click();entries[5].click();
 assert.deepEqual(calls,[['show',undefined],['settings',undefined],['schedules',false],['theme','light'],['quit',undefined]]);
});
test('coalesces short bursts, flushes sustained writes by the ceiling, and cancels pending work',t=>{
 t.mock.timers.enable({apis:['setTimeout']});
 let count=0;const c=coalescer(()=>count++,{wait:12,maxWait:30});
 const tick=ms=>t.mock.timers.tick(ms);
 c.push();tick(4);c.push();tick(4);c.push();tick(11);assert.equal(count,0);
 tick(1);assert.equal(count,1);
 for(let i=0;i<7;i++){c.push();tick(4);}
 assert.equal(count,1);c.push();tick(2);assert.equal(count,2);
 c.push();c.cancel();tick(40);assert.equal(count,2);
});
