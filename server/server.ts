// Test-only bridge: HTTP POST /rpc {cmd,arg} -> extension over WebSocket. Serves the test page.
const page=`<!doctype html><title>AGENT TEST TAB</title><body style="font:20px system-ui;margin:40px;background:#fffbe6">
<h2>Agent test tab</h2><button id=b style="font-size:24px;position:absolute;left:60px;top:100px;width:200px;height:50px">Click me</button>
<input style="position:absolute;left:60px;top:180px;font-size:20px;width:400px">
<div id=c style="position:absolute;top:260px;left:60px;font-size:40px"></div>
<script>window.raf=0;window.clicks=0;b.onclick=()=>{clicks++;b.textContent='Clicked '+clicks}; (function f(){raf++;requestAnimationFrame(f)})();
setInterval(()=>{c.textContent=new Date().toLocaleTimeString()+' frames='+raf},100);</script>`;
let sock:any=null; let n=0; const wait=new Map<number,(v:any)=>void>();
Bun.serve({port:8765,hostname:"127.0.0.1",
 async fetch(req,srv){const u=new URL(req.url);
  if(u.pathname==="/ws") return srv.upgrade(req)?undefined:new Response("no",{status:400});
  if(u.pathname==="/page") return new Response(page,{headers:{"content-type":"text/html"}});
  if(u.pathname==="/doc") return new Response(`<!doctype html><title>Doc: Client intake notes</title><body style="font:18px Georgia;max-width:700px;margin:40px auto"><h1>Client intake notes</h1>
<p>Call with new vendor, Dec 23.</p><ul><li>Contact name: Maria Lopez</li><li>Email: maria@northwind.test</li><li>Company: Northwind Charging</li><li>Chargers on site: 14</li></ul><p>Notes: wants a demo in January.</p>`,{headers:{"content-type":"text/html"}});
  if(u.pathname==="/form") return new Response(`<!doctype html><title>Form: Vendor signup</title><body style="font:18px system-ui;max-width:600px;margin:40px auto;background:#eef6ff"><h1>Vendor signup (test form)</h1>
<form onsubmit="event.preventDefault();document.getElementById('r').textContent='Submitted: '+[...new FormData(this).values()].join(' | ')">
<p><label>Contact name <input name=n></label></p><p><label>Email <input name=e></label></p><p><label>Company <input name=c></label></p><p><label>Number of chargers <input name=k></label></p>
<p><button>Submit</button></p></form><h2 id=r style="color:green"></h2>`,{headers:{"content-type":"text/html"}});
  if(u.pathname==="/dots.png") return new Response(Bun.file(import.meta.dir+"/dots.png"));
  if(u.pathname==="/status") return new Response(`<!doctype html><title>Claude activity</title><link rel=icon href="/dots.png"><body style="font:16px system-ui;margin:30px"><h2>Claude is working</h2><p id=a>Filling the vendor form…</p>`,{headers:{"content-type":"text/html"}});
  if(u.pathname==="/icon.png") return new Response(Bun.file(import.meta.dir+"/icon.png"));
  if(u.pathname==="/p") return new Response(`<!doctype html><title>${u.searchParams.get("t")}</title><body style="font:20px system-ui;margin:40px"><h1>${u.searchParams.get("t")}</h1><p>Test page.</p>`,{headers:{"content-type":"text/html"}});
  if(u.pathname==="/rpc"){ if(!sock) return Response.json({ok:false,err:"extension not connected"});
    const body=await req.json(); const id=++n; const p=new Promise(r=>wait.set(id,r)); sock.send(JSON.stringify({id,...body}));
    return Response.json(await p);}
  return new Response("no",{status:404});},
 websocket:{open(ws){sock=ws;console.log("ext connected")},message(ws,m){const d=JSON.parse(String(m)); wait.get(d.id)?.(d); wait.delete(d.id);},close(){sock=null}}});
console.log("listening");
