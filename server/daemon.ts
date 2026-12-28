// dia-browser-use daemon: one process for every agent on this Mac.
//  - ws://127.0.0.1:8765/ws      the dia-browser-use extension connects here (chrome-extension:// origins only)
//  - http://127.0.0.1:8765/handoff/<token>   the "needs you" card a handoff opens in Dia
//  - <support>/daemon.sock       MCP servers and the CLI send tool calls here (mode 0600)
import { chmodSync, existsSync, mkdirSync, unlinkSync } from "node:fs";
import { DAEMON_SOCK, EXT_PORT, SUPPORT } from "./paths";
import { groupShownSpaceTabs, onExtEvent, panelList, state, stopTab, takeOver, TOOL_BY_NAME, type Ext } from "./ops";

type Conn = { ws: any; version: string; id: string };
const conns = new Set<Conn>();
const pending = new Map<number, { resolve(v: any): void; reject(e: Error): void; timer: Timer }>();
let seq = 0;

function newest(): Conn[] {
  // The newest extension version wins, so the research copy and the real one can both be loaded.
  // Dia loads the real one in every profile, so several connections can share that version.
  const all = [...conns];
  const top = all.map(c => c.version).sort((a, b) => b.localeCompare(a, undefined, { numeric: true }))[0];
  return all.filter(c => c.version === top);
}

function send(c: Conn, cmd: string, arg: unknown, timeoutMs: number): Promise<any> {
  const id = ++seq;
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => { pending.delete(id); reject(new Error(`extension timed out on ${cmd}`)); }, timeoutMs);
    pending.set(id, { resolve, reject, timer });
    c.ws.send(JSON.stringify({ id, cmd, arg }));
  });
}

// Which profile's connection owns a tab or a group. Chromium tab and group ids are unique across
// the profiles of one browser, so one map per kind is enough.
const tabOwner = new Map<number, Conn>();
const groupOwner = new Map<number, Conn>();
const windowOwner = new Map<number, Conn>();
const MERGED = new Set(["tabs.query", "tabGroups.query", "windows.getAll"]);

function learn(c: Conn, path: string, res: any) {
  const items = Array.isArray(res) ? res : res && typeof res === "object" ? [res] : [];
  for (const it of items) {
    if (path.startsWith("tabs.") && typeof it.id === "number") tabOwner.set(it.id, c);
    if (typeof it.windowId === "number") windowOwner.set(it.windowId, c);
    if (path.startsWith("windows.") && typeof it.id === "number") windowOwner.set(it.id, c);
    if (path.startsWith("tabs.") && typeof it.groupId === "number" && it.groupId >= 0) groupOwner.set(it.groupId, c);
    if (path.startsWith("tabGroups.") && typeof it.id === "number") groupOwner.set(it.id, c);
  }
  if (path === "tabs.group" && typeof res === "number") groupOwner.set(res, c);
}

function tabIdsOf(cmd: string, arg: any): number[] {
  if (cmd === "attach" || cmd === "detach") return typeof arg === "number" ? [arg] : [];
  if (cmd === "cdp") return typeof arg?.[0] === "number" ? [arg[0]] : [];
  if (cmd !== "call") return [];
  const [path, args] = arg as [string, any[]];
  if (!path.startsWith("tabs.")) return [];
  const a = args?.[0];
  if (typeof a === "number") return [a];
  if (Array.isArray(a)) return a.filter(x => typeof x === "number");
  if (a && Array.isArray(a.tabIds)) return a.tabIds;
  if (a && typeof a.tabIds === "number") return [a.tabIds];
  return [];
}

function groupIdOf(cmd: string, arg: any): number | undefined {
  if (cmd !== "call") return;
  const [path, args] = arg as [string, any[]];
  if (path.startsWith("tabGroups.") && typeof args?.[0] === "number") return args[0];
  if (path === "tabs.group" && typeof args?.[0]?.groupId === "number") return args[0].groupId;
}

async function ownerOfTab(cs: Conn[], tabId: number): Promise<Conn | undefined> {
  const known = tabOwner.get(tabId);
  if (known && cs.includes(known)) return known;
  // In Dia, tabs.get also answers for a tab of another profile, but debugger.attach there hangs.
  // So the owner is the connection whose own windows hold the tab's window.
  const found = await Promise.all(cs.map(async c => {
    const t = await send(c, "call", ["tabs.get", [tabId]], 5000).catch(() => undefined);
    if (!t) return undefined;
    const wins: any[] = await send(c, "call", ["windows.getAll", [{}]], 5000).catch(() => []);
    if (!wins.some(w => w.id === t.windowId)) return undefined;
    learn(c, "tabs.get", t);
    return c;
  }));
  return found.find(Boolean);
}

// The profile the user works in: the one with the focused window, else the one with the most tabs.
async function preferred(cs: Conn[]): Promise<Conn> {
  const seen = await Promise.all(cs.map(async c => {
    const [wins, tabs] = await Promise.all([
      send(c, "call", ["windows.getAll", [{}]], 5000).catch(() => []),
      send(c, "call", ["tabs.query", [{}]], 5000).catch(() => []),
    ]);
    learn(c, "tabs.query", tabs);
    return { c, focused: (wins as any[]).some(w => w.focused), tabs: (tabs as any[]).length };
  }));
  seen.sort((a, b) => Number(b.focused) - Number(a.focused) || b.tabs - a.tabs);
  return seen[0].c;
}

async function route(cmd: string, arg: any, timeoutMs: number): Promise<any> {
  const cs = newest();
  if (!cs.length) throw new Error("The dia-browser-use extension is not connected. Is Dia open, and is the extension loaded?");
  const path = cmd === "call" ? (arg as [string, any[]])[0] : "";
  if (cs.length === 1) { const res = await send(cs[0], cmd, arg, timeoutMs); learn(cs[0], path, res); return res; }
  const q = cmd === "call" ? (arg as [string, any[]])[1]?.[0] : undefined;
  const current = path === "tabs.query" && (q?.lastFocusedWindow || q?.currentWindow);
  if (MERGED.has(path) && !current) {
    // One profile that does not answer must not hold the answer of the others. Measured in the lab: tabGroups.query
    // never returns in a profile that has a Chromium window no Dia window owns.
    const parts = await Promise.all(cs.map(c => send(c, cmd, arg, Math.min(timeoutMs, 5000)).then(r => (learn(c, path, r), r as any[]), () => [] as any[])));
    return parts.flat();
  }
  let c: Conn | undefined;
  const tabIds = tabIdsOf(cmd, arg);
  if (tabIds.length) c = await ownerOfTab(cs, tabIds[0]);
  const gid = groupIdOf(cmd, arg);
  if (!c && gid !== undefined) {
    if (!groupOwner.has(gid)) await route("call", ["tabGroups.query", [{}]], 5000);
    c = groupOwner.get(gid);
  }
  if (!c && path === "tabs.create" && typeof q?.windowId === "number") {
    // A window the daemon has not seen (such as the agent window of another profile): ask every profile.
    if (!windowOwner.has(q.windowId)) await route("call", ["windows.getAll", [{}]], 5000);
    c = windowOwner.get(q.windowId);
  }
  if (!c) c = await preferred(cs);
  const res = await send(c, cmd, arg, timeoutMs);
  learn(c, path, res);
  return res;
}

// One line per extension connection: its version and what its profile holds now.
async function connectionReport() {
  return Promise.all([...conns].map(async c => {
    const tabs = c.version.startsWith("1") ? await send(c, "call", ["tabs.query", [{}]], 4000).catch(() => null) : null;
    const wins = c.version.startsWith("1") ? await send(c, "call", ["windows.getAll", [{}]], 4000).catch(() => null) : null;
    return { version: c.version, tabs: tabs?.length ?? null, windows: wins?.length ?? null, hosts: tabs ? [...new Set(tabs.map((t: any) => { try { return new URL(t.url).host; } catch { return ""; } }))].slice(0, 6) : [] };
  }));
}

const ext: Ext = {
  connected: () => conns.size > 0,
  info: () => { const cs = newest(); return cs.length ? { version: cs[0].version, id: cs[0].id, connections: conns.size, profiles: cs.length } : null; },
  call: (cmd, arg, timeoutMs = 30000) => {
    if (cmd === "connections") return connectionReport();
    // Debug: send one call to one connection, by its place in the connection list.
    if (cmd === "callOn") { const [i, path, args] = arg as [number, string, unknown[]]; const c = [...conns][i]; return c ? send(c, "call", [path, args], timeoutMs) : Promise.reject(new Error("no such connection")); }
    return route(cmd, arg, timeoutMs);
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
    return new Response("dia-browser-use", { status: 404 });
  },
  websocket: {
    open(ws) { const c: Conn = { ws, version: "0", id: "" }; (ws as any).conn = c; conns.add(c); },
    message(ws, raw) {
      const msg = JSON.parse(String(raw));
      const c: Conn = (ws as any).conn;
      if (msg.event === "hello") { c.version = msg.version ?? "0"; c.id = msg.id ?? ""; sendUi(c); return; }
      if (msg.event === "panel") { panel(msg).then(r => ws.send(JSON.stringify({ panel: msg.rid, ...r }))); return; }
      if (msg.event) { onExtEvent(msg); return; }
      const p = pending.get(msg.id);
      if (!p) return;
      pending.delete(msg.id);
      clearTimeout(p.timer);
      msg.ok ? p.resolve(msg.res) : p.reject(new Error(msg.err));
    },
    close(ws) {
      const c: Conn = (ws as any).conn;
      conns.delete(c);
      for (const m of [tabOwner, groupOwner, windowOwner]) for (const [k, v] of m) if (v === c) m.delete(k);
    },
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

// An agent's tabs in a hidden space get the agent's group when the user shows that space.
let grouping = false;
setInterval(async () => {
  if (grouping || !ext.connected()) return;
  grouping = true;
  try { await groupShownSpaceTabs(ext); } catch {} finally { grouping = false; }
}, 1500);

// ---------- toolbar icon ----------
// The toolbar icon has two states: "inuse" while any agent holds a tab (also while it waits for the
// user), otherwise "standby". Each tab row shows the detail. The daemon sends the state when it changes.
let ui = { mode: "standby" };
function uiState() {
  return { mode: state.work.size > 0 && !state.stopped ? "inuse" : "standby" };
}
function sendUi(c: Conn) {
  if (c.version.startsWith("0") || c.version === "1.0.0") return;
  send(c, "ui", ui, 3000).catch(() => {});
}
setInterval(() => {
  const next = uiState();
  if (next.mode === ui.mode) return;
  ui = next;
  for (const c of conns) sendUi(c);
}, 300);

// ---------- the toolbar list ----------
// The extension's toolbar list asks for the agent tabs, and sends the user's "Take over" and "Stop".
// Only the extension can send these: the socket accepts chrome-extension:// origins only.
async function panel(msg: any): Promise<{ ok: boolean; res?: any; err?: string }> {
  const ctx = { ext, agent: "user" };
  try {
    if (msg.op === "list") return { ok: true, res: await panelList(ctx) };
    if (msg.op === "takeover") return { ok: true, res: await takeOver(ctx, Number(msg.tabId)) };
    if (msg.op === "stop") return { ok: true, res: await stopTab(ctx, Number(msg.tabId)) };
    return { ok: false, err: `unknown panel op ${msg.op}` };
  } catch (e: any) { return { ok: false, err: e?.message ?? String(e) }; }
}

// ---------- client socket ----------
// Bun's socket.write sends only what fits now and returns the byte count, so keep the rest
// and send it on drain. Without this a large reply (a page's text) lost its end, and the caller hung.
function sendLine(sock: any, line: string) {
  sock.out = Buffer.concat([sock.out ?? Buffer.alloc(0), Buffer.from(line + "\n")]);
  flush(sock);
}
function flush(sock: any) {
  while (sock.out?.length) {
    const n = sock.write(sock.out);
    if (n <= 0) return;
    sock.out = sock.out.subarray(n);
  }
}
if (existsSync(DAEMON_SOCK)) unlinkSync(DAEMON_SOCK);
Bun.listen({
  unix: DAEMON_SOCK,
  socket: {
    open(sock) { (sock as any).buf = ""; },
    drain(sock) { flush(sock); },
    async data(sock, chunk) {
      (sock as any).buf += chunk.toString();
      let nl: number;
      while ((nl = (sock as any).buf.indexOf("\n")) >= 0) {
        const line = (sock as any).buf.slice(0, nl);
        (sock as any).buf = (sock as any).buf.slice(nl + 1);
        let req: any;
        try { req = JSON.parse(line); } catch { sendLine(sock, JSON.stringify({ ok: false, err: "bad json" })); continue; }
        handle(req).then(reply => sendLine(sock, JSON.stringify({ id: req.id, ...reply })));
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

console.log(`dia-browser-use daemon ${process.pid}: ws://127.0.0.1:${EXT_PORT}/ws, ${DAEMON_SOCK}`);
