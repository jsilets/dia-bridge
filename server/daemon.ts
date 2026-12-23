// dia-bridge daemon: one process for every agent on this Mac.
//  - ws://127.0.0.1:8765/ws      the dia-bridge extension connects here (chrome-extension:// origins only)
//  - http://127.0.0.1:8765/handoff/<token>   the "needs you" card a handoff opens in Dia
//  - <support>/daemon.sock       MCP servers and the CLI send tool calls here (mode 0600)
import { chmodSync, existsSync, mkdirSync, unlinkSync } from "node:fs";
import { DAEMON_SOCK, EXT_PORT, SUPPORT } from "./paths";
import { onExtEvent, state, TOOL_BY_NAME, type Ext } from "./ops";

type Conn = { ws: any; version: string; id: string };
const conns = new Set<Conn>();
const pending = new Map<number, { resolve(v: any): void; reject(e: Error): void; timer: Timer }>();
let seq = 0;

function primary(): Conn | undefined {
  // The newest extension version wins, so the research copy and the real one can both be loaded.
  return [...conns].sort((a, b) => b.version.localeCompare(a.version, undefined, { numeric: true }))[0];
}

const ext: Ext = {
  connected: () => conns.size > 0,
  info: () => { const p = primary(); return p ? { version: p.version, id: p.id, connections: conns.size } : null; },
  call(cmd, arg, timeoutMs = 30000) {
    const c = primary();
    if (!c) return Promise.reject(new Error("The dia-bridge extension is not connected. Is Dia open, and is the extension loaded?"));
    const id = ++seq;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => { pending.delete(id); reject(new Error(`extension timed out on ${cmd}`)); }, timeoutMs);
      pending.set(id, { resolve, reject, timer });
      c.ws.send(JSON.stringify({ id, cmd, arg }));
    });
  },
};

const esc = (s: string) => s.replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]!));
function handoffPage(token: string, h: { message: string; done: boolean }) {
  return `<!doctype html><meta charset=utf-8><title>${h.done ? "Done" : "Needs you"}: ${esc(h.message.slice(0, 60))}</title>
<body style="font:18px -apple-system,system-ui;max-width:560px;margin:80px auto;color:#222">
<p style="font-size:13px;color:#888;letter-spacing:.04em;text-transform:uppercase">An agent needs you</p>
<h1 style="font-size:26px;font-weight:600;line-height:1.3">${esc(h.message)}</h1>
<p style="color:#666">Do this step yourself, then press the button. The agent waits until then.</p>
<form method=post action="/handoff/${token}/done"><button ${h.done ? "disabled" : ""} style="font-size:17px;padding:10px 22px;border-radius:10px;border:0;background:${h.done ? "#ccc" : "#222"};color:#fff">${h.done ? "Done" : "I did it"}</button></form>`;
}

mkdirSync(SUPPORT, { recursive: true, mode: 0o700 });

Bun.serve({
  port: EXT_PORT,
  hostname: "127.0.0.1",
  async fetch(req, srv) {
    const u = new URL(req.url);
    if (u.pathname === "/ws") {
      const origin = req.headers.get("origin") ?? "";
      if (!origin.startsWith("chrome-extension://")) return new Response("forbidden", { status: 403 });
      return srv.upgrade(req, { data: { origin } }) ? undefined : new Response("upgrade failed", { status: 400 });
    }
    const m = u.pathname.match(/^\/handoff\/([0-9a-f-]{36})(\/done)?$/);
    if (m) {
      const h = state.handoffs.get(m[1]);
      if (!h) return new Response("unknown", { status: 404 });
      if (m[2] && req.method === "POST") { h.done = true; return Response.redirect(`/handoff/${m[1]}`, 303); }
      return new Response(handoffPage(m[1], h), { headers: { "content-type": "text/html; charset=utf-8" } });
    }
    return new Response("dia-bridge", { status: 404 });
  },
  websocket: {
    open(ws) { const c: Conn = { ws, version: "0", id: "" }; (ws as any).conn = c; conns.add(c); },
    message(ws, raw) {
      const msg = JSON.parse(String(raw));
      const c: Conn = (ws as any).conn;
      if (msg.event === "hello") { c.version = msg.version ?? "0"; c.id = msg.id ?? ""; return; }
      if (msg.event) { onExtEvent(msg); return; }
      const p = pending.get(msg.id);
      if (!p) return;
      pending.delete(msg.id);
      clearTimeout(p.timer);
      msg.ok ? p.resolve(msg.res) : p.reject(new Error(msg.err));
    },
    close(ws) { conns.delete((ws as any).conn); },
  },
});

// The research extension (0.x) has no hello; ask it.
setInterval(async () => {
  for (const c of conns) if (c.version === "0") {
    const id = ++seq;
    pending.set(id, { resolve: v => { c.version = String(v); }, reject: () => {}, timer: setTimeout(() => pending.delete(id), 3000) });
    c.ws.send(JSON.stringify({ id, cmd: "version" }));
  }
}, 2000);

// ---------- client socket ----------
if (existsSync(DAEMON_SOCK)) unlinkSync(DAEMON_SOCK);
Bun.listen({
  unix: DAEMON_SOCK,
  socket: {
    open(sock) { (sock as any).buf = ""; },
    async data(sock, chunk) {
      (sock as any).buf += chunk.toString();
      let nl: number;
      while ((nl = (sock as any).buf.indexOf("\n")) >= 0) {
        const line = (sock as any).buf.slice(0, nl);
        (sock as any).buf = (sock as any).buf.slice(nl + 1);
        let req: any;
        try { req = JSON.parse(line); } catch { sock.write(JSON.stringify({ ok: false, err: "bad json" }) + "\n"); continue; }
        handle(req).then(reply => sock.write(JSON.stringify({ id: req.id, ...reply }) + "\n"));
      }
    },
  },
});
chmodSync(DAEMON_SOCK, 0o600);

async function handle(req: any): Promise<{ ok: boolean; res?: any; err?: string }> {
  if (req.tool === "resume") { state.stopped = null; return { ok: true, res: "agents may run again" }; }
  if (req.tool === "ping") return { ok: true, res: { pid: process.pid } };
  const tool = TOOL_BY_NAME.get(req.tool);
  if (!tool) return { ok: false, err: `unknown tool ${req.tool}` };
  try { return { ok: true, res: await tool.run({ ext, agent: String(req.agent || "agent") }, req.args ?? {}) }; }
  catch (e: any) { return { ok: false, err: e?.message ?? String(e) }; }
}

console.log(`dia-bridge daemon ${process.pid}: ws://127.0.0.1:${EXT_PORT}/ws, ${DAEMON_SOCK}`);
