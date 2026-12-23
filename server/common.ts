export const rpc=async(cmd:string,arg?:any)=>{const r=await (await fetch("http://127.0.0.1:8765/rpc",{method:"POST",body:JSON.stringify({cmd,arg})})).json(); if(!r.ok) throw new Error(cmd+": "+r.err); return r.res;};
export const sh=(...a:string[])=>Bun.spawnSync(a).stdout.toString().trim();
export const front=()=>sh("osascript","-e",'tell application "System Events" to get name of first process whose frontmost is true');
export const diaTab=()=>sh("osascript","-e",'tell application "Dia" to get title of active tab of window 1');
export const sleep=(ms:number)=>new Promise(r=>setTimeout(r,ms));
