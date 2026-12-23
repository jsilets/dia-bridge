// Test-only RPC: a local script sends commands over a WebSocket; the extension runs them.
let ws;
const detaches=[];
chrome.debugger.onDetach.addListener((src,reason)=>detaches.push({tabId:src.tabId,reason,t:Date.now()}));
const H={
  version:()=>'0.7',
  inspect:()=>{const o={}; for(const k of Object.keys(chrome)) {try{o[k]=Object.keys(chrome[k]||{})}catch(e){o[k]=String(e)}} return o;},
  query:q=>chrome.tabs.query(q||{}),
  getTab:id=>chrome.tabs.get(id),
  ungroup:ids=>chrome.tabs.ungroup(ids).then(()=>'ok'),
  move:([ids,p])=>chrome.tabs.move(ids,p),
  groupInto:([ids,groupId])=>chrome.tabs.group({tabIds:ids,groupId}),
  newGroup:([ids,title,color])=>chrome.tabs.group({tabIds:ids}).then(g=>chrome.tabGroups.update(g,{title,color:color||'grey'})),
  groupGet:id=>chrome.tabGroups.get(id),
  groupUpdate:([id,p])=>chrome.tabGroups.update(id,p),
  groupQuery:()=>chrome.tabGroups.query({}),
  detaches:()=>detaches,
  windows:()=>chrome.windows.getAll({populate:true}),
  createTab:a=>chrome.tabs.create(a),
  updateTab:([id,p])=>chrome.tabs.update(id,p),
  closeTab:id=>chrome.tabs.remove(id),
  createWindow:a=>chrome.windows.create(a),
  updateWindow:([id,p])=>chrome.windows.update(id,p),
  closeWindow:id=>chrome.windows.remove(id),
  group:([ids,title])=>chrome.tabs.group({tabIds:ids}).then(g=>chrome.tabGroups.update(g,{title,color:'purple'})),
  attach:id=>chrome.debugger.attach({tabId:id},'1.3').then(()=>'ok'),
  detach:id=>chrome.debugger.detach({tabId:id}).then(()=>'ok'),
  cdp:([id,m,p])=>chrome.debugger.sendCommand({tabId:id},m,p||{}),
  // generic: call any chrome.* API by path, e.g. ["tabs.ungroup",[123]]
  call:([path,args])=>{const parts=path.split('.');let o=chrome;for(const k of parts.slice(0,-1))o=o[k];return o[parts.at(-1)](...(args||[]));},
  reload:()=>{setTimeout(()=>chrome.runtime.reload(),100);return 'reloading';},
};
function connect(){
  if(ws&&ws.readyState<2) return;
  ws=new WebSocket('ws://127.0.0.1:8765/ws');
  ws.onmessage=async e=>{const {id,cmd,arg}=JSON.parse(e.data);
    try{ws.send(JSON.stringify({id,ok:true,res:await H[cmd](arg)}));}catch(err){ws.send(JSON.stringify({id,ok:false,err:String(err.message||err)}));}};
  ws.onclose=()=>setTimeout(connect,1000);
}
chrome.alarms.create('keep',{periodInMinutes:0.5}); chrome.alarms.onAlarm.addListener(connect);
chrome.runtime.onInstalled.addListener(connect); chrome.runtime.onStartup.addListener(connect); connect();
