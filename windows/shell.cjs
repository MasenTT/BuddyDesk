'use strict';
const THEMES={system:'跟随系统',light:'浅色',dark:'深色'};
function trayMenu(state, actions) {
  return [
    {label:'打开 BuddyDesk',click:actions.show},
    {label:'设置…',click:actions.settings},
    {label:'显示定时任务会话',type:'checkbox',checked:state.showScheduled,click:(item)=>actions.schedules(item.checked)},
    {label:'主题',submenu:Object.entries(THEMES).map(([theme,label])=>({label,type:'radio',checked:state.theme===theme,click:()=>actions.theme(theme)}))},
    {type:'separator'},
    {label:'退出 BuddyDesk',click:actions.quit}
  ];
}
// Keep repeated events bounded by maxWait, not endlessly postponed by an active write stream.
function coalescer(fn,{wait=90,maxWait=260}={}) {
  let delay=null, ceiling=null;
  const cancel=()=>{clearTimeout(delay);clearTimeout(ceiling);delay=ceiling=null;};
  const flush=()=>{cancel();fn();};
  return {push(){clearTimeout(delay);delay=setTimeout(flush,wait);if(!ceiling)ceiling=setTimeout(flush,maxWait);},cancel};
}
module.exports={trayMenu,coalescer,THEMES};
