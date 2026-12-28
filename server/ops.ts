// Every tool dia-browser-use offers. The daemon runs these; the MCP server and the CLI only forward to it.
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { hostAvailable, hostCall } from "./agenthost";
import { EXT_PORT, SHOTS } from "./paths";

export type Ext = { call(cmd: string, arg?: unknown, timeoutMs?: number): Promise<any>; connected(): boolean; info(): any };
export type Ctx = { ext: Ext; agent: string };

const COLORS: Record<string, string> = { claude: "orange", codex: "cyan", gemini: "blue", cursor: "purple" };
const sleep = (ms: number) => new Promise(r => setTimeout(r, ms));

// ---------- shared state ----------
export const state = {
  stopped: null as null | { at: number },          // the user clicked OK on the debug bar
  attached: new Set<number>(),                       // tabs with a debugger session
  refs: new Map<number, Map<string, number>>(),      // tabId -> ref -> backendDOMNodeId
  work: new Map<number, WorkRecord>(),               // tabs an agent is working on, and how to put them back
  agentGroups: new Map<string, number>(),            // `${agent}:${windowId}` -> groupId for tabs the agent opened
  handoffs: new Map<string, { message: string; done: boolean; tabId?: number; created: number }>(),
  agentWindows: new Set<number>(),                   // Chromium window ids of the hidden agent window, one per profile
  needs: new Map<number, { agent: string; reason: string; since: number }>(), // tabs that wait for the user's own hands
  lines: new Map<number, { agent: string; text: string; at: number }>(),      // the line under each agent tab's title
  refNames: new Map<number, Map<string, string>>(),  // tabId -> ref -> what the element says, for the line
  taken: new Map<number, { agent: string; how: "took over" | "stopped"; at: number }>(), // tabs the user took back in the toolbar list
};
// space: for a tab in the hidden agent window, the space it belongs to, so "Take over" can move it there.
type WorkRecord = { agent: string; mode: "nested" | "wrapped" | "opened" | "hidden" | "inspace"; originalGroup: number; index: number; windowId: number; agentGroup: number; icon?: string; space?: string };

export function agentLabel(agent: string): string {
  const a = agent.toLowerCase();
  if (a.includes("claude")) return "Claude";
  if (a.includes("codex")) return "Codex";
  if (a.includes("gemini")) return "Gemini";
  if (a.includes("cursor")) return "Cursor";
  if (/\bgpt|openai|chatgpt/.test(a)) return "GPT";
  const word = agent.replace(/[-_]+/g, " ").trim().split(/\s+/)[0] || "Agent";
  return word[0].toUpperCase() + word.slice(1);
}
// An agent's group carries only its name. The tab rows show what the agent does.
const groupTitle = (agent: string) => agentLabel(agent);
const AGENT_NAMES = new Set(["Claude", "Codex", "Gemini", "Cursor", "GPT"]);

// ---------- the line under the tab title ----------
// Each action sets one short line for its tab: the agent's own words when it passes `intent`,
// or a line dia-browser-use writes from the action itself. Dia shows it under the tab's title.
function setLine(ctx: Ctx, tabId: number, text: string) {
  if (state.needs.has(tabId) && !text.startsWith("Needs")) return; // the user's step stays on show until it is done
  const line = text.replace(/\s+/g, " ").trim().slice(0, 80);
  state.lines.set(tabId, { agent: ctx.agent, text: line, at: Date.now() });
  rowLine(ctx, tabId, line, line.startsWith("Needs"));
  if (!line.startsWith("Needs")) acting(ctx, tabId);
}

// ---------- Dia's own agent signals on the tab row ----------
// The core writes them where Dia computes the row, and keeps them (keep: true): it checks the row
// twice a second and writes them again when Dia changed them, for example when the user opens the tab.
//   the agent acts now          -> the hand cursor
//   the agent holds the tab     -> the "•••" pill (2.5 s after its last action; off after 2 minutes idle)
//   the tab needs the user      -> the blue dot and an italic line, such as "Needs your password"
//   the agent finished the tab  -> the done check, until the agent works on the tab again, the tab
//                                  closes, or the agent group that holds it is removed
const contentIds = new Map<number, string>();
const diaTabIds = new Map<number, string>();  // Chromium tab id -> Dia's own tab id, so a changing title does not lose the row
const rowTimers = new Map<number, Timer[]>();
// Dia's own tab id and the content pane id for a Chromium tab. The core's diatab finds the content pane
// whose tabSessionID is the Chromium tab id, in any window, space and profile. No URL and no title count.
async function rowIds(ctx: Ctx, tabId: number): Promise<{ tab?: string; content?: string } | null> {
  if (!(await hostAvailable())) return null;
  if (!diaTabIds.has(tabId) || !contentIds.has(tabId)) {
    // One core lookup per tab at a time: a burst of row signals shares it.
    let p = rowLookups.get(tabId);
    if (!p) { p = hostCall("diatab", { chromeTabId: tabId }).catch(() => null).finally(() => rowLookups.delete(tabId)); rowLookups.set(tabId, p); }
    const r: any = await p;
    if (!r?.tab) return {};
    diaTabIds.set(tabId, r.tab);
    contentIds.set(tabId, r.pane);
  }
  return { tab: diaTabIds.get(tabId), content: contentIds.get(tabId) };
}
const rowLookups = new Map<number, Promise<any>>();
// The sidebar row of a Chromium tab, for the core's row commands: "id:<Dia tab id>". Throws when Dia has no such tab.
async function rowRef(ctx: Ctx, tabId: number): Promise<string> {
  const ids = await rowIds(ctx, tabId);
  if (!ids?.tab) throw new Error(`Dia has no tab for tab ${tabId}`);
  return `id:${ids.tab}`;
}
// endWithGroup: the core ends the signals when the row leaves its group (Dia sends no event for a removed group).
async function rowSignal(ctx: Ctx, tabId: number, set: Record<string, unknown>, endWithGroup = false) {
  const ids = await rowIds(ctx, tabId);
  if (!ids?.tab) return;
  await hostCall("agentstatus", { tab: ids.tab, content: ids.content, push: true, keep: true, endWithGroup, set }).catch(() => {});
}
// Whether a finished tab's done check ends with its group: only when the tab stays in an agent group.
// A tab the agent opened stays in its agent group. In the other modes, finish itself removes that group.
export function doneEndsWithGroup(mode: string | undefined, groupId: number, agentGroups: Iterable<number>): boolean {
  if (mode === "opened") return true;
  if (mode) return false;
  return groupId >= 0 && [...agentGroups].includes(groupId);
}
// The second line of the row. The core keeps it on show through Dia's redraws; empty text clears it.
async function rowLine(ctx: Ctx, tabId: number, text: string, italic = false) {
  const ids = await rowIds(ctx, tabId);
  if (!ids?.tab) return;
  await hostCall("rowline", { tab: ids.tab, text, status: italic }).catch(() => {});
}
// Dia's agent hand on the page, drawn by the core over the shown web view (it draws nothing for a tab
// the user does not see). It flies to (x, y) in CSS pixels; this waits for the flight, at most 600 ms,
// so the click lands when the hand arrives. "hide" takes it away; the core also hides it after 8 s idle.
async function pageCursor(ctx: Ctx, tabId: number, action: "move" | "click" | "type" | "hide", p?: { x: number; y: number }) {
  const ids = await rowIds(ctx, tabId);
  if (!ids?.tab) return;
  const r: any = await hostCall("pagecursor", { tab: ids.tab, action, ...(p ? { x: p.x, y: p.y } : {}) }).catch(() => null);
  const flight = Number(r?.flight);
  if (flight > 0) await sleep(Math.min(flight, 0.6) * 1000);
}
function clearRowTimers(tabId: number) { for (const t of rowTimers.get(tabId) ?? []) clearTimeout(t); rowTimers.delete(tabId); }
function acting(ctx: Ctx, tabId: number) {
  clearRowTimers(tabId);
  rowSignal(ctx, tabId, { cursor: true, isAgentWorking: false, isWaitingForUser: false, isAgentUnread: false, doneStickerCount: 0 });
  rowTimers.set(tabId, [
    setTimeout(() => { if (!state.needs.has(tabId)) rowSignal(ctx, tabId, { cursor: false, isAgentWorking: true }); }, 2500),
    setTimeout(() => { if (!state.needs.has(tabId)) { rowSignal(ctx, tabId, { cursor: false, isAgentWorking: false }); rowLine(ctx, tabId, ""); } }, 120000),
  ]);
}
function waitingRow(ctx: Ctx, tabId: number, question: string) {
  clearRowTimers(tabId);
  rowSignal(ctx, tabId, { cursor: false, isAgentWorking: false, isWaitingForUser: true, waitingQuestion: question });
}
function doneRow(ctx: Ctx, tabId: number, endWithGroup = false) {
  clearRowTimers(tabId);
  rowLine(ctx, tabId, "");
  rowSignal(ctx, tabId, { cursor: false, isAgentWorking: false, isWaitingForUser: false, isAgentUnread: true, doneStickerCount: 1 }, endWithGroup);
}
function clearRow(ctx: Ctx, tabId: number) {
  clearRowTimers(tabId);
  state.needs.delete(tabId);
  rowLine(ctx, tabId, "");
  rowSignal(ctx, tabId, { cursor: false, isAgentWorking: false, isWaitingForUser: false, isAgentUnread: false, doneStickerCount: 0 });
}
const hostOf = (url: string) => { try { return new URL(url).hostname.replace(/^www\./, ""); } catch { return "the page"; } };
const quoted = (tabId: number, ref: string) => { const n = state.refNames.get(tabId)?.get(ref); return n ? `"${n.slice(0, 40)}"` : ref; };
const intent = { type: "string", description: "Optional: what you are doing, in a few words, such as \"Filling the vendor form\". Dia shows it under the tab title." };
const groupColor = (agent: string) => COLORS[agentLabel(agent).toLowerCase()] ?? "grey";

// ---------- needs you ----------
// dia-browser-use decides when a tab needs the user, not the agent. After each action it checks the page
// for a step only the user may do. The tab's line then says what the user must do, macOS shows a
// notification, and every action on the tab stops until the step is gone.
const BLOCKER_JS = `(() => {
  const vis = e => { const r = e.getBoundingClientRect(), s = getComputedStyle(e); return r.width > 0 && r.height > 0 && s.visibility !== 'hidden' && s.display !== 'none'; };
  const any = sel => [...document.querySelectorAll(sel)].some(vis);
  if (any('input[type=password]')) return 'a password';
  if (any('input[autocomplete=one-time-code]')) return 'a one-time code';
  if (any('input[autocomplete^=cc-], input[name*=cardnumber i], input[name*=card_number i]')) return 'card details';
  if (any('iframe[src*="recaptcha"], iframe[src*="hcaptcha"], iframe[src*="challenges.cloudflare.com"]')) return 'a captcha';
  return '';
})()`;

async function blockerOf(ctx: Ctx, tabId: number): Promise<string> {
  try {
    const r = await cdp(ctx, tabId, "Runtime.evaluate", { expression: BLOCKER_JS, returnByValue: true });
    return String(r.result?.value ?? "");
  } catch { return ""; }
}

function needsMessage(tabId: number) {
  const n = state.needs.get(tabId)!;
  return `The page asks for ${n.reason}. Agents must not enter it. Dia now shows the user that tab ${tabId} needs them. Tell the user in your chat what you need, then call wait_for_user with tabId ${tabId}.`;
}

// Runs after an action. Returns the message for the agent when the tab now needs the user.
async function checkNeeds(ctx: Ctx, tabId: number): Promise<string | undefined> {
  if (state.needs.has(tabId)) return needsMessage(tabId);
  const reason = await blockerOf(ctx, tabId);
  if (!reason) return;
  state.needs.set(tabId, { agent: ctx.agent, reason, since: Date.now() });
  setLine(ctx, tabId, `Needs your ${reason.replace(/^an? /, "")}`);
  waitingRow(ctx, tabId, state.lines.get(tabId)!.text);
  const note = `${agentLabel(ctx.agent)} needs you: the page asks for ${reason}.`;
  Bun.spawn(["/usr/bin/osascript", "-e", `display notification ${JSON.stringify(note)} with title "dia-browser-use"`]);
  watchNeeds(ctx, tabId);
  return needsMessage(tabId);
}

// Clears "needs you" when the step is gone: the page moved on, or the tab closed.
function watchNeeds(ctx: Ctx, tabId: number) {
  const tick = async () => {
    const n = state.needs.get(tabId);
    if (!n) return;
    const tab = await getTab(ctx, tabId).catch(() => null);
    if (!tab) { state.needs.delete(tabId); return; }
    if (tab.status === "complete" && !(await blockerOf(ctx, tabId))) {
      state.needs.delete(tabId);
      setLine(ctx, tabId, "Continuing");
      return;
    }
    setTimeout(tick, 1500);
  };
  setTimeout(tick, 1500);
}

function refuseIfNeeds(tabId: number) {
  if (state.needs.has(tabId)) throw new Error(needsMessage(tabId));
}

// ---------- small wrappers ----------
const call = (ctx: Ctx, path: string, ...args: unknown[]) => ctx.ext.call("call", [path, args]);
const getTab = (ctx: Ctx, tabId: number) => call(ctx, "tabs.get", tabId);

// allowTaken: finish and wait_for_user still accept a tab the user took back.
function needTab(args: any, allowTaken = false): number {
  const id = Number(args.tabId);
  if (!Number.isInteger(id)) throw new Error("tabId is required (get it from tabs_list or tab_open)");
  if (!allowTaken) refuseIfTaken(id);
  return id;
}
function refuseIfTaken(tabId: number) {
  const t = state.taken.get(tabId);
  if (!t) return;
  throw new Error(t.how === "took over"
    ? `The user took over tab ${tabId}. It is the user's tab now. Do not act on it. Ask the user in your chat what to do next.`
    : `The user stopped your work on tab ${tabId}. Do not retry it. Ask the user in your chat what to do next.`);
}

async function cdp(ctx: Ctx, tabId: number, method: string, params: object = {}) {
  refuseIfTaken(tabId);
  if (state.stopped) throw new Error("Stopped: the user clicked OK on Dia's debug bar. Do not retry. Ask the user to run `dia-browser-use resume` if they want agents back.");
  if (!state.attached.has(tabId)) {
    await ctx.ext.call("attach", tabId);
    forgetPageData(tabId);  // a new debugger session: the console is off, and the old requests belong to earlier work
    state.attached.add(tabId);
    // read_network needs the requests from the start of the work, so the tab reports them from now on.
    await ctx.ext.call("cdp", [tabId, "Network.enable", {}]).catch(() => {});
  }
  return ctx.ext.call("cdp", [tabId, method, params]);
}

// ---- network requests and console messages ----
// The extension forwards these CDP events for each attached tab. The daemon keeps the newest ones for each tab.
// It keeps no request headers and no request body: they can hold a cookie, a token or a password.
type NetReq = { id: string; method: string; url: string; type?: string; status?: number; mime?: string; failed?: string; ms?: number; bytes?: number; t0: number };
type LogLine = { level: string; text: string; url?: string; line?: number };
const KEEP = 300;
const net = new Map<number, NetReq[]>(), logs = new Map<number, LogLine[]>(), consoleOn = new Set<number>();
function keep<T>(m: Map<number, T[]>, tabId: number, item: T) {
  const list = m.get(tabId) ?? [];
  list.push(item);
  if (list.length > KEEP) list.shift();
  m.set(tabId, list);
}
const lastReq = (tabId: number, id: string) => net.get(tabId)?.findLast(r => r.id === id);
const argText = (o: any) => o?.type === "string" ? o.value : o?.value !== undefined ? JSON.stringify(o.value) : String(o?.description ?? o?.unserializableValue ?? o?.type ?? "");
function onCdpEvent(tabId: number, method: string, p: any) {
  if (method === "Network.requestWillBeSent") {
    // A redirect uses the same request id again. The old entry gets the status of the redirect.
    const before = p.redirectResponse && lastReq(tabId, p.requestId);
    if (before) { before.status = p.redirectResponse.status; before.ms = Math.round((p.timestamp - before.t0) * 1000); }
    keep(net, tabId, { id: p.requestId, method: p.request?.method ?? "GET", url: String(p.request?.url ?? "").slice(0, 2000), type: p.type, t0: p.timestamp });
  } else if (method === "Network.responseReceived") {
    const r = lastReq(tabId, p.requestId);
    if (r) { r.status = p.response?.status; r.mime = p.response?.mimeType; r.type = p.type ?? r.type; }
  } else if (method === "Network.loadingFinished") {
    const r = lastReq(tabId, p.requestId);
    if (r) { r.ms = Math.round((p.timestamp - r.t0) * 1000); r.bytes = p.encodedDataLength; }
  } else if (method === "Network.loadingFailed") {
    const r = lastReq(tabId, p.requestId);
    if (r) { r.failed = p.blockedReason ? `blocked: ${p.blockedReason}` : p.canceled ? "canceled" : (p.errorText || "failed"); r.ms = Math.round((p.timestamp - r.t0) * 1000); }
  } else if (method === "Runtime.consoleAPICalled") {
    const f = p.stackTrace?.callFrames?.[0];
    keep(logs, tabId, { level: p.type === "warning" ? "warn" : p.type, text: (p.args ?? []).map(argText).join(" ").slice(0, 2000), url: f?.url || undefined, line: f ? f.lineNumber + 1 : undefined });
  } else if (method === "Runtime.exceptionThrown") {
    const d = p.exceptionDetails ?? {};
    keep(logs, tabId, { level: "exception", text: String(d.exception?.description ?? d.text ?? "").slice(0, 2000), url: d.url || undefined, line: d.lineNumber !== undefined ? d.lineNumber + 1 : undefined });
  } else if (method === "Log.entryAdded") {
    const e = p.entry ?? {};
    keep(logs, tabId, { level: e.level === "warning" ? "warn" : e.level, text: String(e.text ?? "").slice(0, 2000), url: e.url || undefined, line: e.lineNumber !== undefined ? e.lineNumber + 1 : undefined });
  }
}
function forgetPageData(tabId: number) { net.delete(tabId); logs.delete(tabId); consoleOn.delete(tabId); }
// Both tools need the events that extension 1.4.0 forwards. An older extension would give an empty list that looks like a quiet page.
function needEvents(ctx: Ctx) {
  const [major, minor] = String(ctx.ext.info()?.version ?? "0").split(".").map(Number);
  if (major < 1 || (major === 1 && minor < 4)) throw new Error("Dia runs an older dia-browser-use extension that does not report network requests or console messages. Ask the user to quit and open Dia.");
}

export function onExtEvent(ev: any) {
  if (ev.event === "cdp") { if (state.attached.has(ev.tabId)) onCdpEvent(ev.tabId, ev.method, ev.params ?? {}); return; }
  if (ev.event === "tabRemoved") forgetPageData(ev.tabId);
  if (ev.event === "detach") {
    state.attached.delete(ev.tabId);
    state.refs.delete(ev.tabId);
    if (ev.reason === "canceled_by_user") state.stopped = { at: Date.now() };
  }
  if (ev.event === "tabRemoved") { state.attached.delete(ev.tabId); state.refs.delete(ev.tabId); state.work.delete(ev.tabId); state.lines.delete(ev.tabId); clearRowTimers(ev.tabId); contentIds.delete(ev.tabId); diaTabIds.delete(ev.tabId); state.needs.delete(ev.tabId); state.refNames.delete(ev.tabId); groupFailed.delete(ev.tabId); }
}

async function waitLoaded(ctx: Ctx, tabId: number, timeoutMs = 15000) {
  const end = Date.now() + timeoutMs;
  while (Date.now() < end) {
    const t = await getTab(ctx, tabId);
    if (t.status === "complete") return t;
    await sleep(200);
  }
  return getTab(ctx, tabId);
}

// ---------- page snapshot with refs ----------
const INTERACTIVE = new Set(["button", "link", "textbox", "searchbox", "combobox", "checkbox", "radio", "menuitem", "menuitemcheckbox",
  "menuitemradio", "tab", "switch", "slider", "spinbutton", "option", "listbox", "treeitem", "textarea"]);
const CONTEXT = new Set(["heading", "alert", "dialog", "status"]);

async function snapshot(ctx: Ctx, tabId: number, maxLines = 400) {
  const { nodes } = await cdp(ctx, tabId, "Accessibility.getFullAXTree");
  const refs = new Map<string, number>();
  const names = new Map<string, string>();
  const lines: string[] = [];
  let n = 0;
  for (const node of nodes) {
    if (node.ignored) continue;
    const role = node.role?.value;
    const name = (node.name?.value ?? "").toString().replace(/\s+/g, " ").trim().slice(0, 120);
    if (INTERACTIVE.has(role) && node.backendDOMNodeId) {
      const ref = `e${++n}`;
      refs.set(ref, node.backendDOMNodeId);
      if (name) names.set(ref, name);
      const value = node.value?.value ? ` value=${JSON.stringify(String(node.value.value).slice(0, 80))}` : "";
      const props = (node.properties ?? []).filter((p: any) => ["checked", "disabled", "expanded", "selected"].includes(p.name) && p.value?.value)
        .map((p: any) => ` ${p.name}`).join("");
      lines.push(`[${ref}] ${role} ${JSON.stringify(name)}${value}${props}`);
    } else if (CONTEXT.has(role) && name) {
      lines.push(`${role} ${JSON.stringify(name)}`);
    }
    if (lines.length >= maxLines) { lines.push(`… cut at ${maxLines} lines`); break; }
  }
  state.refs.set(tabId, refs);
  state.refNames.set(tabId, names);
  const tab = await getTab(ctx, tabId);
  return `Tab ${tabId}: ${tab.title}\n${tab.url}\n\n${lines.join("\n") || "(no interactive elements)"}`;
}

function refNode(tabId: number, ref: string): number {
  const id = state.refs.get(tabId)?.get(ref);
  if (!id) throw new Error(`Unknown ref ${ref} for tab ${tabId}. Run snapshot again: refs change when the page changes.`);
  return id;
}

async function centerOf(ctx: Ctx, tabId: number, backendNodeId: number) {
  await cdp(ctx, tabId, "DOM.scrollIntoViewIfNeeded", { backendNodeId }).catch(() => {});
  const { model } = await cdp(ctx, tabId, "DOM.getBoxModel", { backendNodeId });
  const q = model.content;
  return { x: (q[0] + q[2] + q[4] + q[6]) / 4, y: (q[1] + q[3] + q[5] + q[7]) / 4 };
}

// A tab in a space the user is not looking at has a viewport of 0x0, so a mouse event there hits nothing.
// Give the page a viewport for the length of the click, then take it away again.
async function withViewport<T>(ctx: Ctx, tabId: number, fn: () => Promise<T>): Promise<T> {
  const v = (await cdp(ctx, tabId, "Page.getLayoutMetrics", {}).catch(() => null))?.cssLayoutViewport;
  if (!v || (v.clientWidth > 0 && v.clientHeight > 0)) return fn();
  await cdp(ctx, tabId, "Emulation.setDeviceMetricsOverride", { width: 1280, height: 900, deviceScaleFactor: 0, mobile: false });
  try { return await fn(); } finally { await cdp(ctx, tabId, "Emulation.clearDeviceMetricsOverride", {}).catch(() => {}); }
}

async function mouseClick(ctx: Ctx, tabId: number, x: number, y: number, clickCount = 1) {
  await cdp(ctx, tabId, "Input.dispatchMouseEvent", { type: "mouseMoved", x, y });
  await cdp(ctx, tabId, "Input.dispatchMouseEvent", { type: "mousePressed", x, y, button: "left", clickCount });
  await cdp(ctx, tabId, "Input.dispatchMouseEvent", { type: "mouseReleased", x, y, button: "left", clickCount });
}

const KEYS: Record<string, { key: string; code: string; keyCode: number; text?: string }> = {
  Enter: { key: "Enter", code: "Enter", keyCode: 13, text: "\r" }, Tab: { key: "Tab", code: "Tab", keyCode: 9 },
  Escape: { key: "Escape", code: "Escape", keyCode: 27 }, Backspace: { key: "Backspace", code: "Backspace", keyCode: 8 },
  ArrowDown: { key: "ArrowDown", code: "ArrowDown", keyCode: 40 }, ArrowUp: { key: "ArrowUp", code: "ArrowUp", keyCode: 38 },
  ArrowLeft: { key: "ArrowLeft", code: "ArrowLeft", keyCode: 37 }, ArrowRight: { key: "ArrowRight", code: "ArrowRight", keyCode: 39 },
  PageDown: { key: "PageDown", code: "PageDown", keyCode: 34 }, PageUp: { key: "PageUp", code: "PageUp", keyCode: 33 },
};
async function pressKey(ctx: Ctx, tabId: number, name: string) {
  const k = KEYS[name];
  if (!k) throw new Error(`Unknown key ${name}. Known: ${Object.keys(KEYS).join(", ")}`);
  await cdp(ctx, tabId, "Input.dispatchKeyEvent", { type: "keyDown", key: k.key, code: k.code, windowsVirtualKeyCode: k.keyCode, text: k.text });
  await cdp(ctx, tabId, "Input.dispatchKeyEvent", { type: "keyUp", key: k.key, code: k.code, windowsVirtualKeyCode: k.keyCode });
}

// ---------- groups ----------
async function agentGroupFor(ctx: Ctx, tabId: number, windowId: number): Promise<number> {
  const key = `${ctx.agent}:${windowId}`;
  const known = state.agentGroups.get(key);
  if (known != null) {
    try { await call(ctx, "tabs.group", { tabIds: [tabId], groupId: known }); return known; } catch { state.agentGroups.delete(key); }
  }
  const g = await call(ctx, "tabs.group", { tabIds: [tabId], createProperties: { windowId } });
  await call(ctx, "tabGroups.update", g, { title: groupTitle(ctx.agent), color: groupColor(ctx.agent) });
  state.agentGroups.set(key, g);
  sleep(400).then(() => setGroupIcon(ctx, tabId)).catch(() => {}); // the agent's mark; does not hold up the tool
  return g;
}

// Gives the group an icon slot; the core then draws the agent's own mark there (Claude, GPT, Gemini).
async function setGroupIcon(ctx: Ctx, tabId: number, icon = "circlesInHexagon") {
  if (!(await hostAvailable())) return "skipped: AgentHost not running";
  try { await hostCall("icon", { tab: await rowRef(ctx, tabId), icon }); await hostCall("agentlogos", {}).catch(() => {}); return "set"; } catch (e: any) { return `failed: ${e.message}`; }
}

// Put an agent marker around a tab the user already has, without changing the user's own group.
async function startWork(ctx: Ctx, tabId: number) {
  if (state.work.has(tabId)) return state.work.get(tabId)!;
  const tab = await getTab(ctx, tabId);
  const rec: WorkRecord = { agent: ctx.agent, mode: "wrapped", originalGroup: tab.groupId, index: tab.index, windowId: tab.windowId, agentGroup: -1 };
  // A tab already in an agent group (from an earlier run) stays there: no group inside a group.
  const current = tab.groupId >= 0 ? await call(ctx, "tabGroups.get", tab.groupId).catch(() => null) : null;
  if (current && (AGENT_NAMES.has(current.title) || [...state.agentGroups.values()].includes(tab.groupId))) {
    const own: WorkRecord = { ...rec, mode: "opened", agentGroup: tab.groupId };
    state.work.set(tabId, own);
    await rowIds(ctx, tabId);
    return own;
  }
  if (tab.groupId >= 0) {
    if (!(await hostAvailable())) throw new Error("This tab is inside the user's group. A nested agent group needs the AgentHost tweak, which is not running.");
    await hostCall("nest", { tab: await rowRef(ctx, tabId) });
    await sleep(400);
    const now = await getTab(ctx, tabId);
    if (now.groupId === tab.groupId) throw new Error("Dia did not make the nested group");
    rec.mode = "nested";
    rec.agentGroup = now.groupId;
  } else {
    rec.agentGroup = await call(ctx, "tabs.group", { tabIds: [tabId] });
  }
  await call(ctx, "tabGroups.update", rec.agentGroup, { title: groupTitle(ctx.agent), color: groupColor(ctx.agent) });
  state.work.set(tabId, rec);
  await sleep(250);  // let Dia lay out the renamed group before its menu is read
  rec.icon = await setGroupIcon(ctx, tabId);
  return rec;
}

// A tab that an agent works on in a space the user does not see has no Chrome group (see openInSpace).
// When the user shows that space, the daemon gives the tab the agent's group, as in the shown space.
// The space must still be shown just before the group call: a group moves a tab out of a hidden space.
const groupFailed = new Set<number>();
export async function groupShownSpaceTabs(ext: Ext) {
  const waiting = [...state.work].filter(([id, r]) => r.agentGroup < 0 && r.space && (r.mode === "opened" || r.mode === "inspace") && !groupFailed.has(id) && !state.taken.has(id));
  if (!waiting.length || !(await hostAvailable())) return 0;
  let n = 0;
  for (const [tabId, rec] of waiting) {
    const shown = new Set((await spaceTabs()).filter((s: any) => s.shown).map((s: any) => s.space));
    if (!shown.has(rec.space) || state.work.get(tabId) !== rec) continue;
    const ctx = { ext, agent: rec.agent };
    try {
      const tab = await getTab(ctx, tabId);
      if (rec.mode === "opened") {
        rec.agentGroup = await agentGroupFor(ctx, tabId, tab.windowId);
        rec.windowId = tab.windowId; rec.index = tab.index;
      } else {
        // The user's own tab: the same group that work_on_tab gives it, so finish puts the tab back.
        state.work.delete(tabId);
        (await startWork(ctx, tabId)).space = rec.space;
      }
      n++;
    } catch {
      groupFailed.add(tabId);
      if (!state.work.has(tabId)) state.work.set(tabId, rec);
    }
  }
  return n;
}

// mark "done" shows Dia's done check on the row. "clear" removes every agent signal: the user took the tab back.
async function finishWork(ctx: Ctx, tabId: number, closeOpened: boolean, mark: "done" | "clear" = "done") {
  const rec = state.work.get(tabId);
  if (state.attached.has(tabId)) { await ctx.ext.call("detach", tabId).catch(() => {}); state.attached.delete(tabId); }
  state.refs.delete(tabId);
  state.lines.delete(tabId);
  await pageCursor(ctx, tabId, "hide");
  // Only an agent's own tab stays in its agent group after finish; the other modes remove that group.
  // Without a record (finished before), the tab's group counts when it is one of this agent's groups.
  if (mark === "clear") clearRow(ctx, tabId);
  else if (rec?.mode !== "hidden") {
    const now = rec ? null : await getTab(ctx, tabId).catch(() => null);
    doneRow(ctx, tabId, doneEndsWithGroup(rec?.mode, now?.groupId ?? -1, state.agentGroups.values()));
  }
  if (!rec) return { tabId, restored: "nothing to restore" };
  state.work.delete(tabId);
  if (rec.mode === "hidden") {
    // The user cannot see the hidden agent window, so its tabs always close.
    await call(ctx, "tabs.remove", tabId).catch(() => {});
    return { tabId, restored: "closed the tab in the hidden agent window" };
  }
  if (rec.mode === "opened") {
    if (closeOpened) { await call(ctx, "tabs.remove", tabId).catch(() => {}); return { tabId, restored: "closed the tab the agent opened" }; }
    return { tabId, restored: "left the agent's tab open in its group" };
  }
  if (rec.mode === "inspace") return { tabId, restored: "nothing moved: the tab stayed in its space" };
  if (rec.mode === "nested") {
    let how = "api";
    if (await hostAvailable()) {
      try { await hostCall("run", { kind: "group", tab: await rowRef(ctx, tabId), item: "Separate Tabs" }); how = "separate"; } catch { how = "api"; }
    }
    await sleep(300);
    const now = await getTab(ctx, tabId);
    if (now.groupId !== rec.originalGroup) await call(ctx, "tabs.group", { tabIds: [tabId], groupId: rec.originalGroup });
    await call(ctx, "tabs.move", tabId, { index: rec.index }).catch(() => {});
    return { tabId, restored: `back in the user's group (${how})` };
  }
  await call(ctx, "tabs.ungroup", [tabId]);
  await call(ctx, "tabs.move", tabId, { index: rec.index }).catch(() => {});
  return { tabId, restored: "ungrouped, back at its old place" };
}

// ---------- other spaces ----------
// Dia keeps one tab list per space. The user's window shows one space; the hidden agent window
// (made by the AgentHost core) can show any other one, with the same Chromium profile and logins.

async function spaceTabs(space?: string, titles = false) {
  return hostCall("spacetabs", { ...(space ? { space } : {}), titles }) as Promise<any[]>;
}

async function agentWindowFor(space: string): Promise<number> {
  const r = await hostCall("agentspace", { space }, 20000);
  if (!Number.isInteger(r?.chromeWindowId)) throw new Error(`the agent window has no Chromium window for ${space}`);
  state.agentWindows.add(r.chromeWindowId);
  return r.chromeWindowId;
}

// ---------- Dia's own tab store (core commands; "capabilities" says which work in this Dia) ----------
// The core calls Dia's tab store for the window and the profile that hold a known tab ("forTab"),
// so it never needs to show the space. A new tab goes in as Dia's own "open in background" tab.
type Panes = { pane: string; tabSessionID: number | null }[];
const tabPanes = async (window: string, forTab: string, tab: string): Promise<Panes> =>
  ((await hostCall("tabpanes", { window, forTab, tab })) as any).panes ?? [];

// Waits until Dia gives the pane a Chromium page (its tabSessionID is the Chromium tab id) and the extension knows that tab.
async function loadedPane(ctx: Ctx, window: string, forTab: string, tab: string, timeoutMs = 10000) {
  const end = Date.now() + timeoutMs;
  while (Date.now() < end) {
    const p = (await tabPanes(window, forTab, tab).catch(() => [] as Panes)).find(p => typeof p.tabSessionID === "number");
    if (p && await getTab(ctx, p.tabSessionID!).catch(() => null)) return p as { pane: string; tabSessionID: number };
    await sleep(300);
  }
  throw new Error("Dia did not load a page for the new tab in time");
}

// A sleeping tab of any space wakes in place: Dia opens a background carrier tab with the same URL and
// loads it, the core moves the loaded pane into the sleeping tab and closes the carrier in the same turn
// (so the space keeps one row and its selection), then closes the old sleeping pane. The tab keeps its id.
async function wakeNative(ctx: Ctx, space: any, diaTab: any) {
  const window = space.window, forTab = diaTab.id;
  const old = await tabPanes(window, forTab, diaTab.id);
  const live = old.find(p => typeof p.tabSessionID === "number");
  if (live && await getTab(ctx, live.tabSessionID!).catch(() => null)) return { tabId: live.tabSessionID!, woke: false };
  const index = space.tabs.findIndex((t: any) => t.id === diaTab.id);
  const carrier: any = await hostCall("bgtab", { window, forTab, space: space.space, url: diaTab.url, index: index + 1 });
  const loaded = await loadedPane(ctx, window, forTab, carrier.tab);
  const moved: any = await hostCall("movecontent", { window, forTab, pane: loaded.pane, tab: diaTab.id, index: 0, closeTab: carrier.tab });
  if (!moved.moved) throw new Error("Dia did not move the loaded page into the tab");
  if (old.length) await hostCall("closepanes", { window, forTab, panes: old.map(p => p.pane), behavior: 0, source: 4 });
  await hostCall("flushtabs", { window, forTab }).catch(() => {});
  return { tabId: loaded.tabSessionID, woke: true };
}

// A new tab in a space the user does not see: Dia's own background tab, at the end of the space's Recents.
async function newTabNative(ctx: Ctx, space: any, url: string) {
  const forTab = space.tabs.find((t: any) => !t.pinned && !t.favorite)?.id ?? space.tabs[0]?.id;
  if (!forTab) throw new Error(`${space.space} has no tab, so dia-browser-use cannot find its tab store; open a tab there once`);
  const made: any = await hostCall("bgtab", { window: space.window, forTab, space: space.space, url, index: space.tabs.length });
  const loaded = await loadedPane(ctx, space.window, forTab, made.tab);
  await hostCall("flushtabs", { window: space.window, forTab }).catch(() => {});
  return { tabId: loaded.tabSessionID, diaTabId: made.tab as string };
}

async function openInSpace(ctx: Ctx, a: any) {
  const spaces = await spaceTabs();
  if (a.diaTabId) {
    let space: any, diaTab: any;
    for (const s of spaces) for (const t of s.tabs) if (t.id === a.diaTabId) { diaTab = t; space = s; }
    if (!diaTab) throw new Error(`no Dia tab with id ${a.diaTabId} (get ids from space_tabs)`);
    const r = await wakeNative(ctx, space, diaTab);
    diaTabIds.set(r.tabId, diaTab.id);
    // The user's tab in a space the user does not see stays out of any Chrome group: Dia keeps groups in the
    // shown space, so a group moves the tab out of its space (measured on Dia 1.63). The row line marks it.
    if (!space.shown && !state.work.has(r.tabId)) {
      const tab = await getTab(ctx, r.tabId);
      state.work.set(r.tabId, { agent: ctx.agent, mode: "inspace", originalGroup: tab.groupId, index: tab.index, windowId: tab.windowId, agentGroup: -1, space: space.space });
    }
    const done = await waitLoaded(ctx, r.tabId);
    return { tabId: r.tabId, space: space.space, where: r.woke ? "your tab, loaded in place" : "your tab, already loaded", url: done.url };
  }
  if (!a.space || !a.url) throw new Error("give diaTabId, or space and url");
  if (a.background) {
    const windowId = await agentWindowFor(a.space);
    const tab = await call(ctx, "tabs.create", { windowId, url: a.url, active: true });
    await call(ctx, "tabs.update", tab.id, { autoDiscardable: false });
    state.work.set(tab.id, { agent: ctx.agent, mode: "hidden", originalGroup: -1, index: tab.index, windowId, agentGroup: -1, space: a.space });
    const done = await waitLoaded(ctx, tab.id);
    return { tabId: tab.id, space: a.space, where: "hidden agent window", url: done.url };
  }
  const space = spaces.find((s: any) => s.space === a.space);
  if (!space) throw new Error(`no space named ${a.space}`);
  if (!space.shown) {
    const r = await newTabNative(ctx, space, a.url);
    diaTabIds.set(r.tabId, r.diaTabId);
    const tab = await getTab(ctx, r.tabId);
    await call(ctx, "tabs.update", r.tabId, { autoDiscardable: false });
    // No Chrome group here. Dia keeps Chrome groups in the space that the user sees, so tabs.group moves
    // the tab out of its hidden space (measured on Dia 1.63: into the shown space, or into the agent window).
    // The row line marks the tab as the agent's. groupShownSpaceTabs adds the group when the user shows the space.
    state.work.set(r.tabId, { agent: ctx.agent, mode: "opened", originalGroup: -1, index: tab.index, windowId: tab.windowId, agentGroup: -1, space: a.space });
    const done = await waitLoaded(ctx, r.tabId);
    const needsUser = await checkNeeds(ctx, r.tabId);
    return { tabId: r.tabId, diaTabId: r.diaTabId, space: a.space, where: "new tab at the end of the space", url: done.url, ...(needsUser ? { needsUser } : {}) };
  }
  // The space the user sees: a plain new tab in that window, in the agent's group.
  const tab = await call(ctx, "tabs.create", { windowId: (await hostCall("shownwindow", { window: space.window })).chromeWindowId, url: a.url, active: false });
  await call(ctx, "tabs.update", tab.id, { autoDiscardable: false });
  const g = await agentGroupFor(ctx, tab.id, tab.windowId);
  state.work.set(tab.id, { agent: ctx.agent, mode: "opened", originalGroup: -1, index: tab.index, windowId: tab.windowId, agentGroup: g });
  const done = await waitLoaded(ctx, tab.id);
  const needsUser = await checkNeeds(ctx, tab.id);
  return { tabId: tab.id, space: a.space, where: "new tab in the agent's group", url: done.url, ...(needsUser ? { needsUser } : {}) };
}

// ---------- the toolbar list: the user takes a tab back ----------
// The list in the dia-browser-use toolbar icon shows every tab an agent holds. "Take over" gives the tab to the
// user and shows it. "Stop" ends the agent's work on the tab and leaves the tab where it is. After either,
// every agent call on that tab fails with a message that tells the agent to ask the user.

export async function panelList(ctx: Ctx) {
  // The space of each tab, so the list can show the work in spaces the user is not looking at.
  const spaces: any[] = await hostAvailable() ? await spaceTabs().catch(() => []) : [];
  const spaceOf = async (tabId: number, rec: any): Promise<{ space: string; here: boolean }> => {
    if (rec.mode === "hidden") return { space: rec.space ?? "", here: false };
    const dia: any = spaces.length ? await hostCall("diatab", { chromeTabId: tabId }).catch(() => null) : null;
    const s = dia && spaces.find(sp => sp.tabs.some((t: any) => t.id === dia.tab));
    return { space: s?.space ?? rec.space ?? "", here: s ? !!s.shown : true };
  };
  const rows = await Promise.all([...state.work.entries()].map(async ([tabId, rec]) => {
    const tab = await getTab(ctx, tabId).catch(() => null);
    if (!tab) return null;
    const need = state.needs.get(tabId);
    const where = await spaceOf(tabId, rec);
    return {
      tabId, agent: agentLabel(rec.agent), title: tab.title || hostOf(tab.url), host: hostOf(tab.url), favIconUrl: tab.favIconUrl ?? "",
      line: need ? `Needs your ${need.reason.replace(/^an? /, "")}` : state.lines.get(tabId)?.text ?? "",
      needsYou: !!need, hidden: rec.mode === "hidden", space: where.space, here: where.here,
    };
  }));
  // A tab that needs the user comes first: it is the one the user must act on.
  const tabs = rows.filter(Boolean).sort((a, b) => Number(b!.needsYou) - Number(a!.needsYou));
  return { stopped: !!state.stopped, tabs };
}

// A tab in the hidden agent window lives only in that window. Its page moves into a new tab at the end of
// its space, in the user's window, with the page as it is (same Chromium tab, same form fields and scroll).
async function moveToSpace(ctx: Ctx, tabId: number, spaceName: string): Promise<string> {
  const from: any = await hostCall("diatab", { chromeTabId: tabId });
  if (!from?.pane) throw new Error("Dia has no tab for this page");
  const space = (await spaceTabs()).find((s: any) => s.space === spaceName);
  if (!space) throw new Error(`no space named ${spaceName}`);
  const forTab = space.tabs.find((t: any) => !t.pinned && !t.favorite)?.id ?? space.tabs[0]?.id;
  if (!forTab) throw new Error(`${spaceName} has no tab, so dia-browser-use cannot find its tab store`);
  const made: any = await hostCall("bgtab", { window: space.window, forTab, space: spaceName, url: "about:blank", index: space.tabs.length });
  const moved: any = await hostCall("movecontent", { window: space.window, forTab, pane: from.pane, tab: made.tab, index: 0 });
  if (!moved.moved) {
    await hostCall("wtutab", { window: space.window, forTab, fn: "_dismissTab", tab: made.tab }).catch(() => {});
    throw new Error("Dia did not move the page into the space");
  }
  await hostCall("closepanes", { window: space.window, forTab, panes: [made.pane], behavior: 0, source: 4 }).catch(() => {});
  await hostCall("flushtabs", { window: space.window, forTab }).catch(() => {});
  // The empty tab left in the agent window closes. The user never sees that window.
  await hostCall("wtutab", { window: from.window, forTab: from.tab, fn: "_dismissTab", tab: from.tab }).catch(() => {});
  diaTabIds.set(tabId, made.tab);
  contentIds.set(tabId, from.pane);
  return made.tab;
}

function letGo(tabId: number, agent: string, how: "took over" | "stopped") {
  state.taken.set(tabId, { agent, how, at: Date.now() });
  state.work.delete(tabId);
}

export async function takeOver(ctx: Ctx, tabId: number) {
  const rec = state.work.get(tabId);
  if (!rec) throw new Error("No agent holds this tab");
  let diaTab: string | undefined;
  if (rec.mode === "hidden") {
    if (!rec.space) throw new Error("dia-browser-use does not know the space of this tab");
    if (state.attached.has(tabId)) { await ctx.ext.call("detach", tabId).catch(() => {}); state.attached.delete(tabId); }
    state.refs.delete(tabId);
    state.lines.delete(tabId);
    diaTab = await moveToSpace(ctx, tabId, rec.space);
    clearRow(ctx, tabId);
    letGo(tabId, rec.agent, "took over");
  } else {
    await finishWork(ctx, tabId, false, "clear");
    letGo(tabId, rec.agent, "took over");
    diaTab = (await rowIds(ctx, tabId))?.tab;
  }
  if (!diaTab) throw new Error("Dia has no tab for this page");
  const shown: any = await hostCall("showtab", { tab: diaTab });
  return { tabId, took: true, shown: !!shown?.shown, space: shown?.space ?? "" };
}

export async function stopTab(ctx: Ctx, tabId: number) {
  const rec = state.work.get(tabId);
  if (!rec) throw new Error("No agent holds this tab");
  // finishWork closes a tab of the hidden agent window, because the user cannot see it.
  const r = await finishWork(ctx, tabId, false, "clear");
  letGo(tabId, rec.agent, "stopped");
  return { tabId, stopped: true, restored: r.restored };
}

// ---------- the tools ----------
export type Tool = { name: string; description: string; input: Record<string, any>; required?: string[]; run(ctx: Ctx, args: any): Promise<any> };
const num = (description: string) => ({ type: "number", description });
const str = (description: string) => ({ type: "string", description });
const bool = (description: string) => ({ type: "boolean", description });

// install-launchd puts the build id of the daemon bundle here (bun build --define). From source it is "source".
declare const DIA_BROWSER_USE_BUILD: string | undefined;
const DAEMON_BUILD = typeof DIA_BROWSER_USE_BUILD === "string" ? DIA_BROWSER_USE_BUILD : "source";

export const TOOLS: Tool[] = [
  { name: "status", description: "Show whether Dia's extension and the AgentHost tweak are connected, and whether the user stopped agents.",
    input: {}, async run(ctx) {
      return { daemonBuild: DAEMON_BUILD, extension: ctx.ext.connected() ? ctx.ext.info() : "not connected", profiles: ctx.ext.connected() ? await ctx.ext.call("connections", null) : [], agentHost: await hostAvailable(),
        core: await hostCall("capabilities", {}).catch((e: any) => ({ error: String(e?.message ?? e) })),
        stopped: state.stopped ? new Date(state.stopped.at).toISOString() : false, working: [...state.work.keys()],
        lines: Object.fromEntries([...state.lines].map(([id, l]) => [id, { agent: agentLabel(l.agent), line: l.text, needsYou: state.needs.has(id) }])) };
    } },
  { name: "tabs_list", description: "List open Dia tabs with id, title, url, group, and whether the user is looking at it.",
    input: { query: str("Only tabs whose title or url contains this text") }, async run(ctx, a) {
      const tabs = await call(ctx, "tabs.query", {});
      const q = (a.query ?? "").toLowerCase();
      return tabs.filter((t: any) => !q || `${t.title} ${t.url}`.toLowerCase().includes(q))
        .map((t: any) => ({ tabId: t.id, title: t.title, url: t.url, groupId: t.groupId, userIsHere: t.active, windowId: t.windowId }));
    } },
  { name: "groups_list", description: "List Dia tab groups (id, title, color).", input: {}, async run(ctx) {
      return (await call(ctx, "tabGroups.query", {})).map((g: any) => ({ groupId: g.id, title: g.title, color: g.color, collapsed: g.collapsed, windowId: g.windowId }));
    } },
  { name: "tab_open", description: "Open a URL in a new background tab inside this agent's own group. The user's current tab stays in front.",
    input: { url: str("The URL to open") }, required: ["url"], async run(ctx, a) {
      const current = (await call(ctx, "tabs.query", { active: true, lastFocusedWindow: true }))[0];
      const tab = await call(ctx, "tabs.create", { url: a.url, active: false, ...(current ? { windowId: current.windowId } : {}) });
      await call(ctx, "tabs.update", tab.id, { autoDiscardable: false });
      await sleep(300);
      const g = await agentGroupFor(ctx, tab.id, tab.windowId);
      state.work.set(tab.id, { agent: ctx.agent, mode: "opened", originalGroup: -1, index: tab.index, windowId: tab.windowId, agentGroup: g });
      const done = await waitLoaded(ctx, tab.id);
      const needsUser = await checkNeeds(ctx, tab.id);
      return { tabId: tab.id, title: done.title, url: done.url, groupId: g, ...(needsUser ? { needsUser } : {}) };
    } },
  { name: "space_tabs", description: "List the tabs of every Dia space (also spaces the user is not looking at) by Dia tab id and url. Titles only with titles=true, because they are the user's data.",
    input: { space: str("Only this space, such as Work"), query: str("Only tabs whose url or title contains this text"), titles: bool("Include titles") },
    async run(_ctx, a) {
      const q = (a.query ?? "").toLowerCase();
      return (await spaceTabs(a.space, true)).map((s: any) => ({ space: s.space, userIsHere: s.shown,
        tabs: s.tabs.filter((t: any) => !q || `${t.title} ${t.url}`.toLowerCase().includes(q))
          .map((t: any) => ({ diaTabId: t.id, url: t.url, pinned: t.pinned, favorite: t.favorite, ...(a.titles ? { title: t.title } : {}) })) }))
        .filter((s: any) => !q || s.tabs.length);
    } },
  { name: "open_in_space", description: "Get a tabId for a Dia tab in any space, without switching the user's space or bringing Dia forward. diaTabId (from space_tabs): the user's own tab, loaded in place. space and url: a new tab in that space, in the agent's group, where the user can see it. Add background for the hidden agent window instead.",
    input: { diaTabId: str("Dia tab id from space_tabs"), space: str("Space name, such as Work"), url: str("URL to open in that space"), background: bool("Open the URL in the hidden agent window, not in the space's sidebar") },
    run: (ctx, a) => openInSpace(ctx, a) },
  { name: "debug_call_on", description: "Debug only: run one tabs/tabGroups/windows API call on one extension connection, by index from status.profiles.",
    input: { index: num("Connection index"), path: str("API path such as tabs.create"), args: { type: "array", description: "Arguments" } }, required: ["index", "path"],
    async run(ctx, a) { const args = typeof a.args === "string" ? JSON.parse(a.args) : a.args ?? []; return ctx.ext.call("callOn", [a.index, a.path, args]); } },
  { name: "tab_move", description: "Move a tab to an index in its window. Set ungroup to take it out of its group first, or groupId to put it in a group.",
    input: { tabId: num("The tab to move"), index: num("The new index; -1 is the end"), ungroup: { type: "boolean", description: "Take the tab out of its group first" }, groupId: num("A group to put the tab in") },
    required: ["tabId"], async run(ctx, a) {
      const tabId = needTab(a);
      if (a.ungroup) await call(ctx, "tabs.ungroup", [tabId]);
      if (typeof a.groupId === "number") await call(ctx, "tabs.group", { tabIds: [tabId], groupId: a.groupId });
      if (typeof a.index === "number") await call(ctx, "tabs.move", tabId, { index: a.index });
      const t = await getTab(ctx, tabId);
      return { tabId, index: t.index, groupId: t.groupId };
    } },
  { name: "tab_close", description: "Close a tab that an agent opened or that sits in an agent group (named after an agent, such as \"Claude\"). It never closes the user's other tabs.",
    input: { tabId: num("The tab to close") }, required: ["tabId"], async run(ctx, a) {
      const tabId = needTab(a);
      const tab = await getTab(ctx, tabId);
      const group = tab.groupId >= 0 ? await call(ctx, "tabGroups.get", tab.groupId).catch(() => null) : null;
      const agentGroups = new Set([...state.agentGroups.values(), ...[...state.work.values()].map(w => w.agentGroup)]);
      const mine = state.work.get(tabId)?.mode === "opened" || agentGroups.has(tab.groupId) || AGENT_NAMES.has(group?.title ?? "") || / · working$/.test(group?.title ?? "");
      if (!mine) throw new Error("This tab is the user's. tab_close only closes tabs that agents opened or that sit in an agent group.");
      if (state.attached.has(tabId)) { await ctx.ext.call("detach", tabId).catch(() => {}); state.attached.delete(tabId); }
      state.work.delete(tabId);
      await call(ctx, "tabs.remove", tabId);
      return { tabId, closed: true };
    } },
  { name: "work_on_tab", description: "Mark one of the user's existing tabs as in use by this agent: a nested agent group if the tab is in the user's group, otherwise a small agent group in place. Call finish when done.",
    input: { tabId: num("The tab to work on") }, required: ["tabId"], async run(ctx, a) {
      const rec = await startWork(ctx, needTab(a));
      return { tabId: a.tabId, mode: rec.mode, agentGroup: rec.agentGroup, icon: rec.icon };
    } },
  { name: "finish", description: "End work on a tab: detach, and put the tab back exactly where it was. Without tabId, finishes every tab this agent touched.",
    input: { tabId: num("One tab, or leave out for all"), closeOpened: bool("Also close tabs the agent opened (default false)") }, async run(ctx, a) {
      const ids = a.tabId != null ? [needTab(a, true)] : [...state.work.entries()].filter(([, r]) => r.agent === ctx.agent).map(([id]) => id);
      const out = [];
      for (const id of ids) out.push(state.taken.has(id) ? { tabId: id, restored: `nothing: the user ${state.taken.get(id)!.how} this tab` } : await finishWork(ctx, id, !!a.closeOpened));
      return out;
    } },
  { name: "navigate", description: "Load a URL in a tab and wait for it.", input: { tabId: num("Tab"), url: str("URL"), intent }, required: ["tabId", "url"], async run(ctx, a) {
      const tabId = needTab(a);
      setLine(ctx, tabId, a.intent || `Opening ${hostOf(a.url)}`);
      await call(ctx, "tabs.update", tabId, { url: a.url });
      state.refs.delete(tabId);
      await sleep(300);
      const t = await waitLoaded(ctx, tabId);
      // While the page loads, its title can be a bare URL, so the row may not be found yet. Show the line again now.
      const line = state.lines.get(tabId);
      if (line && !state.needs.has(tabId)) { rowLine(ctx, tabId, line.text); acting(ctx, tabId); }
      const needsUser = await checkNeeds(ctx, tabId);
      return { tabId, title: t.title, url: t.url, ...(needsUser ? { needsUser } : {}) };
    } },
  { name: "snapshot", description: "Read a tab as a list of elements with refs like [e5]. Use the refs with click and type. Works on background tabs.",
    input: { tabId: num("Tab"), intent }, required: ["tabId"], async run(ctx, a) {
      const tabId = needTab(a);
      const t = await getTab(ctx, tabId);
      if (!state.needs.has(tabId)) setLine(ctx, tabId, a.intent || `Reading ${hostOf(t.url)}`);
      const text = await snapshot(ctx, tabId);
      // A script or a key can also move the page to a sign-in or code step. Tell the agent here too.
      const needsUser = await checkNeeds(ctx, tabId);
      return needsUser ? `${text}\n\n${needsUser}` : text;
    } },
  { name: "click", description: "Click an element by ref from the latest snapshot. Trusted input, background tab, no real mouse.",
    input: { tabId: num("Tab"), ref: str("Ref like e5"), double: bool("Double click"), intent }, required: ["tabId", "ref"], async run(ctx, a) {
      const tabId = needTab(a);
      refuseIfNeeds(tabId);
      setLine(ctx, tabId, a.intent || `Clicking ${quoted(tabId, a.ref)}`);
      await withViewport(ctx, tabId, async () => {
        const p = await centerOf(ctx, tabId, refNode(tabId, a.ref));
        await pageCursor(ctx, tabId, "click", p);
        await mouseClick(ctx, tabId, p.x, p.y, a.double ? 2 : 1);
      });
      await sleep(600);
      const needsUser = await checkNeeds(ctx, tabId);
      return needsUser ? { clicked: a.ref, needsUser } : `clicked ${a.ref}`;
    } },
  { name: "type", description: "Focus an element by ref and type text into it. Set clear to replace what is there. Set submit to press Enter after.",
    input: { tabId: num("Tab"), ref: str("Ref like e5"), text: str("Text to type"), clear: bool("Replace the current value"), submit: bool("Press Enter after"), intent },
    required: ["tabId", "ref", "text"], async run(ctx, a) {
      const tabId = needTab(a);
      refuseIfNeeds(tabId);
      setLine(ctx, tabId, a.intent || `Typing in ${quoted(tabId, a.ref)}`);
      const backendNodeId = refNode(tabId, a.ref);
      const at = await hostAvailable() ? await centerOf(ctx, tabId, backendNodeId).catch(() => null) : null;
      if (at) await pageCursor(ctx, tabId, "type", at);
      await cdp(ctx, tabId, "DOM.focus", { backendNodeId });
      const field = await cdp(ctx, tabId, "Runtime.evaluate", { returnByValue: true,
        expression: "(e => e ? [e.type || '', e.autocomplete || '', e.name || ''].join('|').toLowerCase() : '')(document.activeElement)" });
      if (/^password\||one-time-code|\|cc-|card.?number/.test(String(field.result?.value ?? "")) && (await checkNeeds(ctx, tabId) ?? true))
        throw new Error(state.needs.has(tabId) ? needsMessage(tabId) : "Agents must not type into this field. Ask the user to fill it.");
      if (a.clear) {
        const { object } = await cdp(ctx, tabId, "DOM.resolveNode", { backendNodeId });
        await cdp(ctx, tabId, "Runtime.callFunctionOn", { objectId: object.objectId,
          functionDeclaration: "function(){ if ('value' in this) { this.value=''; this.dispatchEvent(new Event('input',{bubbles:true})); } else if (this.isContentEditable) this.textContent=''; }" });
      }
      await cdp(ctx, tabId, "Input.insertText", { text: a.text });
      if (a.submit) {
        await pressKey(ctx, tabId, "Enter");
        await sleep(800);
        const needsUser = await checkNeeds(ctx, tabId);
        if (needsUser) return { typed: a.ref, needsUser };
      }
      return `typed into ${a.ref}`;
    } },
  { name: "press", description: "Press a key in a tab: Enter, Tab, Escape, Backspace, arrows, PageUp, PageDown.",
    input: { tabId: num("Tab"), key: str("Key name") }, required: ["tabId", "key"], async run(ctx, a) {
      const tabId = needTab(a);
      refuseIfNeeds(tabId);
      await pressKey(ctx, tabId, a.key);
      // Enter can submit a form, so the next page can ask for a code or a password.
      await sleep(600);
      const needsUser = await checkNeeds(ctx, tabId);
      return needsUser ? { pressed: a.key, needsUser } : `pressed ${a.key}`;
    } },
  { name: "scroll", description: "Scroll a tab by a number of pixels (positive is down), or bring a ref into view.",
    input: { tabId: num("Tab"), dy: num("Pixels down"), ref: str("Ref to scroll into view") }, required: ["tabId"], async run(ctx, a) {
      const tabId = needTab(a);
      if (a.ref) { await cdp(ctx, tabId, "DOM.scrollIntoViewIfNeeded", { backendNodeId: refNode(tabId, a.ref) }); return `scrolled to ${a.ref}`; }
      await cdp(ctx, tabId, "Input.dispatchMouseEvent", { type: "mouseWheel", x: 200, y: 200, deltaX: 0, deltaY: a.dy ?? 600 });
      return `scrolled ${a.dy ?? 600}px`;
    } },
  { name: "read_text", description: "Get the visible text of a tab.", input: { tabId: num("Tab"), max: num("Max characters, default 20000") }, required: ["tabId"],
    async run(ctx, a) {
      const r = await cdp(ctx, needTab(a), "Runtime.evaluate", { expression: "document.body ? document.body.innerText : ''", returnByValue: true });
      return String(r.result?.value ?? "").slice(0, a.max ?? 20000);
    } },
  { name: "evaluate", description: "Run JavaScript in a tab and return the result as JSON.", input: { tabId: num("Tab"), expression: str("JavaScript expression") },
    required: ["tabId", "expression"], async run(ctx, a) {
      const r = await cdp(ctx, needTab(a), "Runtime.evaluate", { expression: a.expression, returnByValue: true, awaitPromise: true });
      if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description ?? r.exceptionDetails.text);
      return r.result?.value ?? null;
    } },
  { name: "read_network", description: "List the network requests of a tab since the agent started work on it: status, method, type, time and URL. Use it to find a failed or slow request after an action. With requestId, returns that request with its response body. Request headers and request bodies are never returned.",
    input: { tabId: num("Tab"), filter: str("Only requests whose URL contains this text"), failedOnly: bool("Only requests that failed or got status 400 or more"), requestId: str("One request, with its response body"), max: num("Max requests, newest last, default 50"), clear: bool("Forget the listed tab's requests after this call, so the next call shows only new ones") },
    required: ["tabId"], async run(ctx, a) {
      const tabId = needTab(a);
      needEvents(ctx);
      await cdp(ctx, tabId, "Network.enable");
      const all = net.get(tabId) ?? [];
      const show = ({ t0, ...r }: NetReq) => r;
      if (a.requestId) {
        const r = all.findLast(x => x.id === a.requestId);
        if (!r) throw new Error(`no request ${a.requestId} in tab ${tabId}`);
        const b = await cdp(ctx, tabId, "Network.getResponseBody", { requestId: r.id }).catch((e: any) => ({ error: String(e?.message ?? e) }));
        return { ...show(r), body: b.error ? undefined : b.base64Encoded ? `(binary, ${b.body.length} base64 characters)` : String(b.body).slice(0, 20000), bodyError: b.error };
      }
      let list = all;
      if (a.filter) list = list.filter(r => r.url.includes(a.filter));
      if (a.failedOnly) list = list.filter(r => r.failed || (r.status ?? 0) >= 400);
      const out = { total: list.length, requests: list.slice(-(a.max ?? 50)).map(show) };
      if (a.clear) net.delete(tabId);
      return out;
    } },
  { name: "read_console", description: "List the console messages and JavaScript errors of a tab. The first call for a tab turns the console on and returns what the page logged before, as far as Dia kept it. Use it to find why a page does not work.",
    input: { tabId: num("Tab"), errorsOnly: bool("Only errors and exceptions"), filter: str("Only messages that contain this text"), max: num("Max messages, newest last, default 50"), clear: bool("Forget the tab's messages after this call, so the next call shows only new ones") },
    required: ["tabId"], async run(ctx, a) {
      const tabId = needTab(a);
      needEvents(ctx);
      // Runtime.enable is on only from the first read: a page can detect it, and bot checks look for it.
      await cdp(ctx, tabId, "Log.enable");  // also attaches, which resets consoleOn
      if (!consoleOn.has(tabId)) {
        await cdp(ctx, tabId, "Runtime.enable");
        consoleOn.add(tabId);
        await Bun.sleep(150);  // Dia sends the messages it kept right after the enable
      }
      let list = logs.get(tabId) ?? [];
      if (a.errorsOnly) list = list.filter(l => l.level === "error" || l.level === "exception");
      if (a.filter) list = list.filter(l => l.text.includes(a.filter));
      const out = { total: list.length, messages: list.slice(-(a.max ?? 50)) };
      if (a.clear) logs.delete(tabId);
      return out;
    } },
  { name: "screenshot", description: "Save a PNG of a tab, even in the background, and return its file path.", input: { tabId: num("Tab") }, required: ["tabId"],
    async run(ctx, a) {
      const tabId = needTab(a);
      const r = await cdp(ctx, tabId, "Page.captureScreenshot", { format: "png" });
      mkdirSync(SHOTS, { recursive: true });
      const path = join(SHOTS, `tab-${tabId}-${Date.now()}.png`);
      await Bun.write(path, Buffer.from(r.data, "base64"));
      return { path };
    } },
  { name: "wait_for", description: "Wait until text shows in a tab, or for a number of milliseconds.",
    input: { tabId: num("Tab"), text: str("Text to wait for"), ms: num("Or just wait this long"), timeoutMs: num("Give up after this, default 15000") },
    required: ["tabId"], async run(ctx, a) {
      const tabId = needTab(a);
      if (!a.text) { await sleep(Math.min(a.ms ?? 1000, 60000)); return "waited"; }
      const end = Date.now() + (a.timeoutMs ?? 15000);
      while (Date.now() < end) {
        const r = await cdp(ctx, tabId, "Runtime.evaluate", { expression: `(document.body?.innerText||'').includes(${JSON.stringify(a.text)})`, returnByValue: true });
        if (r.result?.value) return `found ${JSON.stringify(a.text)}`;
        await sleep(300);
      }
      throw new Error(`timed out waiting for ${JSON.stringify(a.text)}`);
    } },
  { name: "handoff", description: "Ask the user to do a step only they can do (CAPTCHA, 2FA, sign-in, a payment). Shows a card in Dia and a notification. Then call handoff_wait.",
    input: { message: str("What the user must do, in one or two short sentences"), tabId: num("The tab where they must do it") }, required: ["message"],
    async run(ctx, a) {
      // A page that dia-browser-use can read as a sign-in or code step gets the mark on its own tab, not a card.
      if (a.tabId != null && state.work.has(a.tabId)) {
        const needsUser = await checkNeeds(ctx, a.tabId);
        if (needsUser) return { needsUser };
      }
      const token = crypto.randomUUID();
      state.handoffs.set(token, { message: String(a.message), done: false, tabId: a.tabId, created: Date.now() });
      const card = await call(ctx, "tabs.create", { url: `http://127.0.0.1:${EXT_PORT}/handoff/${token}`, active: false });
      await agentGroupFor(ctx, card.id, card.windowId).catch(() => {});
      state.work.set(card.id, { agent: ctx.agent, mode: "opened", originalGroup: -1, index: card.index, windowId: card.windowId, agentGroup: -1 });
      const note = `${agentLabel(ctx.agent)} needs you: ${String(a.message).slice(0, 180)}`;
      Bun.spawn(["/usr/bin/osascript", "-e", `display notification ${JSON.stringify(note)} with title "dia-browser-use"`]);
      return { token, cardTabId: card.id };
    } },
  { name: "wait_for_user", description: "Wait until a tab no longer needs the user (dia-browser-use clears it when the page moves on). Call it after an action returns needsUser.",
    input: { tabId: num("The tab"), timeoutSec: num("Default 600") }, required: ["tabId"],
    async run(_ctx, a) {
      const tabId = needTab(a, true);
      const end = Date.now() + (a.timeoutSec ?? 600) * 1000;
      while (Date.now() < end) {
        if (state.taken.has(tabId)) refuseIfTaken(tabId);
        if (!state.needs.has(tabId)) return "the user is done; continue";
        await sleep(500);
      }
      return "still waiting: the user has not finished";
    } },
  { name: "handoff_wait", description: "Wait until the user marks a handoff as done.", input: { token: str("From handoff"), timeoutSec: num("Default 600") }, required: ["token"],
    async run(ctx, a) {
      const h = state.handoffs.get(a.token);
      if (!h) throw new Error("unknown handoff token");
      const end = Date.now() + (a.timeoutSec ?? 600) * 1000;
      while (Date.now() < end) { if (h.done) return "user is done"; await sleep(500); }
      return "still waiting: the user has not finished";
    } },
  { name: "sidebar", description: "Read the Dia sidebar as AgentHost sees it: every tab row and how deep it sits in groups. Needs the AgentHost tweak.",
    input: {}, run: () => hostCall("rows") },
  { name: "sidebar_menu", description: "List or run an item in a sidebar menu without showing the menu. kind 'tab' is a tab's menu; kind 'group' is the menu of the group that holds the tab. Leave out item to list items. Needs the AgentHost tweak.",
    input: { kind: str("tab or group"), tabId: num("The tab"), item: str("Menu item title; use | for alternatives") }, required: ["kind", "tabId"],
    async run(ctx, a) { const tab = await rowRef(ctx, needTab(a)); return a.item ? hostCall("run", { kind: a.kind, tab, item: a.item }) : hostCall("items", { kind: a.kind, tab }); } },
  { name: "group_icon", description: "Set the icon of the group that holds a tab, by icon name (default circlesInHexagon, the dotted ring), or clear it. Needs the AgentHost tweak.",
    input: { tabId: num("A tab in the group"), icon: str("Icon name"), clear: bool("Remove the icon") }, required: ["tabId"],
    async run(ctx, a) { return hostCall("icon", { tab: await rowRef(ctx, needTab(a)), icon: a.icon ?? "circlesInHexagon", clear: !!a.clear }, 10000); } },
  { name: "group_icon_names", description: "List the icon names that group_icon accepts: every icon in Dia's icon picker. It opens the picker of the group that holds the tab, hidden, and changes nothing. Needs the AgentHost tweak.",
    input: { tabId: num("A tab in any group") }, required: ["tabId"],
    async run(ctx, a) { return hostCall("iconnames", { tab: await rowRef(ctx, needTab(a)) }, 10000); } },
];

export const TOOL_BY_NAME = new Map(TOOLS.map(t => [t.name, t]));
