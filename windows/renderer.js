'use strict';
const $=id=>document.getElementById(id);
const text=(tag,value,cls)=>{const e=document.createElement(tag);e.textContent=value;if(cls)e.className=cls;return e;};
const button=(title,action)=>{const e=text('button',title);e.type='button';e.addEventListener('click',action);return e;};
const phases={running:'运行中',completed:'已完成',waiting:'待处理',failed:'执行失败',planning:'规划中',stopped:'已停止',unknown:'状态未知'};
const phaseHelp={running:'WorkBuddy 有本轮活动证据，任务正在执行。',completed:'有明确的正常结束记录。',waiting:'等待用户输入或确认。',failed:'有明确的异常终止记录。',planning:'任务仍在规划，尚未进入执行。',stopped:'任务已取消或中止。',unknown:'现有证据不足，不等于已停止。'};
const symbols={running:'▷',completed:'✓',waiting:'◷',failed:'!',planning:'◇',stopped:'■',unknown:'?'};
const demoSources=[{id:'demo-a',label:'演示 A'},{id:'demo-b',label:'演示 B'}];
const timeBuckets=[1,3,5,12,24,72,Infinity];
let prefs={theme:'system',hours:'3',show:true,count:true,lastSource:''};
let ledger=Object.create(null);
try{prefs={...prefs,...JSON.parse(localStorage.getItem('board-settings')||'{}')};}catch{}
try{ledger=Object.assign(Object.create(null),JSON.parse(localStorage.getItem('read-evidence-v2')||'{}'));}catch{}
let sources=[], source='', filter='all', expansion='default', opening={}, mode=false;
let noticeTimer, iconTimer, scheduleOpen=null;
const cached=new Map(), errors=new Map(), tokens=new Map(), perSourceTimers=new Map(), retryCount=new Map();
const selectedRows=()=>cached.get(source)||[];
const saved=()=>{try{localStorage.setItem('board-settings',JSON.stringify(prefs));}catch{}};
const tray=()=>buddy.trayState({theme:prefs.theme,showScheduled:prefs.show}).catch(()=>{});
function setTheme(){if(prefs.theme==='system')delete document.documentElement.dataset.theme;else document.documentElement.dataset.theme=prefs.theme;}
const bucket=(time)=>timeBuckets.find(x=>Math.max(0,(Date.now()-time)/3600000)<x)??Infinity;
const fmtTime=(stamp)=>{const d=new Date(stamp), now=new Date();const hh=String(d.getHours()).padStart(2,'0'), mm=String(d.getMinutes()).padStart(2,'0');return (d.toDateString()===now.toDateString()?'':String(d.getMonth()+1).padStart(2,'0')+'/'+String(d.getDate()).padStart(2,'0')+' ')+hh+':'+mm;};
const creditFormatter=new Intl.NumberFormat('zh-CN',{maximumFractionDigits:4});
function showNotice(msg){clearTimeout(noticeTimer);$('notice').textContent=msg;$('notice').hidden=false;noticeTimer=setTimeout(()=>{$('notice').hidden=true;},4500);}
async function openCard(row,id){
  if(id!==source)return;
  let result;try{result=await buddy.open(id,row.id);}catch{}
  if(id!==source)return;
  if(result?.code==='dispatched')return;
  if(result?.code==='UNAVAILABLE'&&result.reason==='IN_FLIGHT')showNotice('正在定位上一条会话，请稍等后再点。');
  else if(result?.code==='UNAVAILABLE')showRouteHelp(row,id,result.reason);
  else if(!result?.ok)showNotice(result?.message||'无法定位该会话。');
}
function showRouteHelp(row,id,reason){
  clearTimeout(noticeTimer);
  const notice=$('notice');
  const copy=button('复制会话名称',async()=>{
    if(id!==source){showNotice('请切回该会话所在的实例后重试。');return;}
    copy.disabled=true;
    try{
      const result=await buddy.copySessionTitle(id,row.id);
      showNotice(result?.ok?'已复制。在正确的 WorkBuddy 实例中搜索会话名称。':'会话已删除或暂时无法核对，未复制。');
    }catch{showNotice('无法复制，请重试。');}
  });
  const explanation={
    NO_WINDOW:'找不到已打开的 WorkBuddy 主窗口。请先打开或从托盘恢复 WorkBuddy，再点这张卡片。',
    MULTIPLE:'当前有多个 WorkBuddy 主窗口，无法确认正确的窗口。请到对应实例按名称搜索。',
    SCOPE:'当前不是已核验的默认单实例，请到对应 WorkBuddy 实例按名称搜索。',
    INSTALL:'当前 WorkBuddy 安装或版本未通过核对。可复制会话名称后手动搜索。',
    PROBE:'这次没有验证到 WorkBuddy 窗口，请稍后重试，或按名称搜索。'
  };
  notice.replaceChildren(text('span',explanation[reason]||'暂不能直达这条会话，可在对应的 WorkBuddy 实例中按名称搜索。'),copy,button('关闭',()=>{notice.hidden=true;}));
  notice.hidden=false;
}
function pickRole(id,row,returnFocus){
  if(!window.Roles.canChoose(id,row)){showNotice('暂时无法核对分组，还不能更换角色。');return;}
  window.Roles.pick(id,row,{onChange:loadDisplay,returnFocus});
}
function card(row,id=source){
  const el=text('article','', 'card '+(row.phase==='unknown'?'unknown':''));
  el.style.setProperty('--phase','var(--'+row.phase+')');
  const open=button('',()=>openCard(row,id));open.className='card-open';
  open.setAttribute('aria-label','在 WorkBuddy 打开 '+row.title);
  const top=text('div','','card-top'), status=text('span','','status-detail');
  status.append(text('span',symbols[row.phase]+' '+phases[row.phase],'pill'));
  if(row.historicalStatus)status.append(text('span','历史状态','hist'));
  top.append(status);
  if(row.unread||row.read)top.append(text('span',row.unread?'● 未读':'✓ 已读','unread'));
  const mid=text('div','','card-mid'), name=text('h3',row.title);name.title=row.title;name.onclick=()=>openCard(row,id);
  const art=button('',event=>{
    if(event.detail===0){clearTimeout(iconTimer);return pickRole(id,row,art);}
    if(event.detail!==1){clearTimeout(iconTimer);return;}
    clearTimeout(iconTimer);iconTimer=setTimeout(()=>openCard(row,id),530);
  });art.className='art-control';art.title='单击打开 WorkBuddy，双击更换角色';art.setAttribute('aria-label','更换角色');
  art.addEventListener('dblclick',event=>{event.preventDefault();clearTimeout(iconTimer);pickRole(id,row,art);});
  art.append(window.Roles.sprite(id,row));mid.append(name,art);
  const bottom=text('div','','card-bottom'), loc=text('span',(row.group?'▤ ':'▱ ')+(row.group||row.folder),'location');
  const detail=(row.group?'分组：'+row.group+'\n':'')+'工作目录：'+row.folder;
  loc.title=detail;loc.setAttribute('aria-label',detail);loc.onclick=()=>openCard(row,id);
  const time=text('time',fmtTime(row.time),'time');time.dateTime=new Date(row.time).toISOString();time.title=new Date(row.time).toLocaleString('zh-CN');time.onclick=()=>openCard(row,id);
  const known=typeof row.credits==='number'&&Number.isFinite(row.credits)&&row.credits>=0;
  const credit=text('span',known?'积分 '+(row.credits>0&&row.credits<0.0001?'<0.0001':creditFormatter.format(row.credits)):'积分 —','session-credits');
  credit.title=known?'本机记录的会话累计消耗':'这条会话暂无积分记录';
  credit.onclick=()=>openCard(row,id);
  const meta=text('span','','session-meta'), divider=text('span','·');
  divider.setAttribute('aria-hidden','true');
  meta.append(credit,divider,time);
  bottom.append(loc,meta);el.append(open,top,mid,bottom);return el;
}
function closeSchedule(){if($('schedule-pop').open)$('schedule-pop').close();}
function schedules(items,anchor){
  const d=$('schedule-pop'), title=$('schedule-title');
  title.textContent=items[0].scheduleName||items[0].title;
  $('schedule-items').replaceChildren(...items.map((x,i)=>{const el=card(x,source);el.style.setProperty('--stagger',Math.min(i,8));return el;}));
  const r=anchor.getBoundingClientRect(), w=Math.min(640,innerWidth-16), x=Math.min(Math.max(r.left,8),innerWidth-w-8);
  d.style.left=x+'px';d.style.top=Math.max(8,Math.min(r.top+8,innerHeight*.23))+'px';
  d.style.setProperty('--origin-x',Math.max(0,Math.min(w,r.left+r.width/2-x))+'px');
  if(!d.open)d.showModal();
  scheduleOpen={anchor};
}
$('schedule-close').addEventListener('click',closeSchedule);
$('schedule-pop').addEventListener('click',event=>{if(event.target===$('schedule-pop'))closeSchedule();});
$('schedule-pop').addEventListener('close',()=>{const prev=scheduleOpen;scheduleOpen=null;if(prev?.anchor?.isConnected)prev.anchor.focus();});
function renderTabs(){
  const visible=mode?demoSources:sources;
  $('instances').replaceChildren(...visible.map(s=>{
    const rows=cached.get(s.id), n=rows?.filter(x=>x.unread&&(prefs.count||!x.schedule)).length;
    const btn=button(s.label,()=>select(s.id));btn.className='instance';btn.setAttribute('aria-pressed',String(s.id===source));
    for(const phase of ['running','completed','waiting']){
      const value=rows?String(rows.filter(x=>x.phase===phase&&(prefs.show||!x.schedule)).length):'—';
      const label=text('span',value,'stats');label.style.setProperty('--stat-color','var(--'+phase+')');label.title=phases[phase]+' '+value;
      btn.append(label);
    }
    if(n)btn.append(text('span','未读 '+n,'unread-total'));
    return btn;
  }));
  $('demo').textContent=mode?'连接本机':'演示模式';
}
function loadDisplay(){
  renderTabs();
  const missing=errors.get(source);
  const shown=selectedRows().filter(x=>prefs.show||!x.schedule);
  $('phases').replaceChildren(...[['all','全部'],...Object.entries(phases)].map(([id,label])=>{
    const count=shown.filter(x=>id==='all'||x.phase===id).length;
    const b=button(label+' '+count,()=>{filter=id;closeSchedule();loadDisplay();});
    b.setAttribute('aria-pressed',String(filter===id));if(id!=='all'){b.style.setProperty('--phase','var(--'+id+')');b.title=phaseHelp[id];}
    return b;
  }));
  const filtered=shown.filter(x=>filter==='all'||x.phase===filter);
  const groups=Map.groupBy(filtered,x=>bucket(x.time));
  const entries=[];
  for(const [key,items] of [...groups].sort(([a],[b])=>a-b)){
    const wrap=document.createElement('details');wrap.open=opening[key]??(expansion==='all'||(expansion==='default'&&key<=Number(prefs.hours)));
    const heading=text('summary',(key===Infinity?'更早会话':'最近 '+key+' 小时')+' · '+items.length+' 条');
    heading.addEventListener('click',()=>{opening[key]=!wrap.open;});
    wrap.append(heading);
    const grid=text('div','','grid'), jobs=Map.groupBy(items.filter(x=>x.scheduleId),x=>x.scheduleId), used=new Set();
    for(const row of items){
      const group=jobs.get(row.scheduleId)||[];
      if(group.length<2){grid.append(card(row));continue;}
      if(used.has(row.scheduleId))continue;
      used.add(row.scheduleId);
      const stack=button('',event=>schedules(group,event.currentTarget));stack.className='stack-button';
      stack.append(text('span','▤ 定时任务','hint'),text('b',row.scheduleName||row.title),text('span',group.length+' 次运行 · 点击展开','hint'));
      grid.append(stack);
    }
    wrap.append(grid);entries.push(wrap);
  }
  if(!entries.length){
    const el=text('div','','empty');el.append(text('h2',source?(missing?'暂时无法读取':'没有可展示的会话'):'尚未连接 WorkBuddy'));
    el.append(text('p',missing||(!source?'添加 WorkBuddy 数据目录，或进入演示模式预览界面。':'可切换状态筛选或在设置中显示定时任务。')));
    if(!source)el.append(button('添加目录',addDirectory));
    $('board').replaceChildren(el);
  }else $('board').replaceChildren(...entries);
  $('note').textContent=mode?'模拟数据 · 不读取本机 WorkBuddy':missing||'本地只读 · 会话定位仅接收已核验的 Windows 实例路由';
}
function confirmed(id,rows){
  if(id.startsWith('demo-'))return rows;
  const now=Date.now(), profile=Object.assign(Object.create(null),ledger[id]||{});
  const result=rows.map(row=>{
    const evidence=row.readEvidence;
    const prev=profile[row.id];
    if(row.nativeUnread===1&&typeof evidence==='string'&&evidence){
      profile[row.id]={evidence,state:'unread',at:now};
      return {...row,read:false};
    }
    if(row.nativeUnread===0&&typeof evidence==='string'&&evidence&&prev?.evidence===evidence&&(prev.state==='unread'||prev.state==='read')){
      profile[row.id]={evidence,state:'read',at:now};
      return {...row,read:true};
    }
    if(prev)delete profile[row.id];
    return {...row,read:false};
  });
  for(const [sid,record] of Object.entries(profile))if(!record||!Number.isFinite(record.at)||now-record.at>30*86400000)delete profile[sid];
  const clipped=Object.entries(profile).sort((a,b)=>b[1].at-a[1].at).slice(0,1000);
  ledger[id]=Object.fromEntries(clipped);
  try{localStorage.setItem('read-evidence-v2',JSON.stringify(ledger));}catch{}
  return result;
}
async function read(id){
  if(!id)return;
  const ticket=(tokens.get(id)||0)+1;tokens.set(id,ticket);
  let result;try{result=await buddy.scan(id);}catch{result={error:'READ'};}
  if(ticket!==tokens.get(id))return;
  if(result.error){
    errors.set(id,result.error==='SCHEMA'?'当前 WorkBuddy 数据格式尚不兼容。':'暂时无法核对数据，可能正在写入。');
    if(id===source&&result.error!=='SCHEMA'&&!perSourceTimers.has(id)&&(retryCount.get(id)||0)<2){
      retryCount.set(id,(retryCount.get(id)||0)+1);const timer=setTimeout(()=>{perSourceTimers.delete(id);if(id===source)read(id);},450);perSourceTimers.set(id,timer);
    }
  }else {
    errors.delete(id);
    retryCount.delete(id);
    const rows=confirmed(id,result.rows).map(row=>({...row,groupVerified:row.groupKnown!==false}));
    cached.set(id,rows);window.Roles.prepare(id,rows);
  }
  if(id===source&&!$('schedule-pop').open)loadDisplay();else renderTabs();
}
function select(id){
  if(source===id&&id)return;clearTimeout(iconTimer);
  closeSchedule();source=id;opening={};filter='all';
  if(id&&!id.startsWith('demo-')){prefs.lastSource=id;saved();}
  loadDisplay();read(id);
}
function setSources(list){sources=list;loadConfig();loadDisplay();}
function loadConfig(){
  $('source-list').replaceChildren(...sources.map(s=>{
    const el=text('div','','source'), name=text('div',''), path=text('span',s.root||'','source-name source-path');
    path.title=s.root||'';name.append(text('span',s.label,'source-name'),path);
    const actions=text('div','','source-actions');
    actions.append(button('重命名',()=>{const input=text('input','', 'source-edit');input.value=s.label;input.maxLength=28;input.setAttribute('aria-label','实例名称');
      const save=async()=>{const r=await buddy.rename(s.id,input.value);$('message').textContent=r.error||'';if(r.sources)setSources(r.sources);};
      actions.replaceChildren(button('保存',save),button('取消',loadConfig));name.replaceChildren(input,path);input.focus();
      input.addEventListener('keydown',e=>{if(e.key==='Enter')save();});}));
    if(s.manual)actions.append(button('解除绑定',async()=>{const r=await buddy.remove(s.id);$('message').textContent=r.error||'';if(!r.sources)return;
      cached.delete(s.id);tokens.set(s.id,(tokens.get(s.id)||0)+1);
      setSources(r.sources);if(source===s.id)select(sources[0]?.id||'');}));
    el.append(name,actions);return el;
  }));
  $('theme').value=prefs.theme;$('hours').value=prefs.hours;
  $('show-tasks').checked=prefs.show;$('count-tasks').checked=prefs.count;
}
function config(){loadConfig();$('message').textContent='';if(!$('config').open)$('config').showModal();}
async function addDirectory(){try{
  const r=await buddy.add();if(r.error){if(!$('config').open)config();$('message').textContent=r.error;return;}
  if(r.sources){mode=false;setSources(r.sources);$('message').textContent='已连接数据目录。';select(r.id);}
}catch{if(!$('config').open)config();$('message').textContent='无法添加目录。';}}
function expand(value){expansion=value;opening={};loadDisplay();}
function theme(value){prefs.theme=value;setTheme();saved();tray();if($('config').open)loadConfig();}
function scheduled(value){prefs.show=value;closeSchedule();saved();loadDisplay();tray();if($('config').open)loadConfig();}
$('settings').addEventListener('click',config);
$('finish').addEventListener('click',()=>$('config').close());$('add').addEventListener('click',addDirectory);
$('demo').addEventListener('click',()=>{mode=!mode;select(mode?'demo-a':sources.find(x=>x.id===prefs.lastSource)?.id||sources[0]?.id||'');if(mode)read('demo-b');});
$('expand').addEventListener('click',()=>expand('all'));$('collapse').addEventListener('click',()=>expand('none'));$('reset').addEventListener('click',()=>expand('default'));
$('theme').addEventListener('change',()=>theme($('theme').value));
$('hours').addEventListener('change',()=>{prefs.hours=$('hours').value;saved();expand('default');});
$('show-tasks').addEventListener('change',()=>scheduled($('show-tasks').checked));
$('count-tasks').addEventListener('change',()=>{prefs.count=$('count-tasks').checked;saved();loadDisplay();});
setTheme();
buddy.onTray((action,value)=>{if(action==='settings')config();else if(action==='schedules')scheduled(value);else if(action==='theme')theme(value);});
buddy.onChange(id=>{if(!mode&&sources.some(x=>x.id===id)){retryCount.delete(id);read(id);}});
(async()=>{
  await window.Roles.ready;
  try{sources=await buddy.sources();}catch{}
  mode=!sources.length;select(mode?'demo-a':sources.find(x=>x.id===prefs.lastSource)?.id||sources[0]?.id);
  if(mode)read('demo-b');else for(const s of sources)if(s.id!==source)read(s.id);
  tray();
})().catch(()=>showNotice('无法初始化角色素材，请确认已完整解压。'));
