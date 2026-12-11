'use strict';
const {contextBridge,ipcRenderer}=require('electron');
function subscribe(channel,callback){const fn=(_, ...args)=>callback(...args);ipcRenderer.on(channel,fn);return ()=>ipcRenderer.removeListener(channel,fn);}
contextBridge.exposeInMainWorld('buddy',{
  sources:()=>ipcRenderer.invoke('sources'),add:()=>ipcRenderer.invoke('add-source'),
  rename:(id,label)=>ipcRenderer.invoke('rename-source',id,label),
  remove:(id)=>ipcRenderer.invoke('remove-source',id),
  scan:(id)=>ipcRenderer.invoke('scan',id),
  open:(id,sid)=>ipcRenderer.invoke('open-session',id,sid),
  copySessionTitle:(id,sid)=>ipcRenderer.invoke('copy-session-title',id,sid),
  trayState:(state)=>ipcRenderer.invoke('tray-state',state),
  onChange:callback=>subscribe('source-changed',callback),
  onTray:callback=>subscribe('tray-action',callback)
});
