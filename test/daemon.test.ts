// Runs the real daemon against a fake Dia extension, and calls it the way the CLI and MCP server do.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const home = mkdtempSync(join(tmpdir(), "dbt-"));
const PORT = 18765;
process.env.DIA_BRIDGE_HOME = home;
process.env.DIA_BRIDGE_PORT = String(PORT);
const { callTool } = await import("../server/client");

// ---- a fake Dia: tabs, groups, and a page with one button and one text box ----
type Tab = { id: number; title: string; url: string; groupId: number; index: number; windowId: number; active: boolean; status: string; autoDiscardable?: boolean };
const tabs: Tab[] = [
  { id: 1, title: "User's doc", url: "https://doc.test/", groupId: -1, index: 0, windowId: 9, active: true, status: "complete" },
  { id: 2, title: "Form", url: "https://form.test/", groupId: -1, index: 1, windowId: 9, active: false, status: "complete" },
];
const groups = new Map<number, any>();
let nextGroup = 100, nextTab = 10;
const cdpLog: any[] = [];
let ext: WebSocket;
let emptyProfile: WebSocket;
const emptyCalls: string[] = [];

function tabsCall(path: string, args: any[]): any {
  const [a, b] = args;
  switch (path) {
    case "tabs.query": return tabs.filter(t => (a?.active ? t.active : true));
    case "tabs.get": { const t = tabs.find(t => t.id === a); if (!t) throw new Error("No tab"); return t; }
    case "tabs.create": { const t: Tab = { id: nextTab++, title: a.url, url: a.url, groupId: -1, index: tabs.length, windowId: a.windowId ?? 9, active: !!a.active, status: "complete" }; tabs.push(t); return t; }
    case "tabs.update": { const t = tabs.find(t => t.id === a)!; Object.assign(t, b); return t; }
    case "tabs.group": { const g = a.groupId ?? nextGroup++; if (!groups.has(g)) groups.set(g, { id: g, title: "", color: "grey" }); for (const id of a.tabIds) tabs.find(t => t.id === id)!.groupId = g; return g; }
    case "tabs.ungroup": for (const id of a) tabs.find(t => t.id === id)!.groupId = -1; return;
    case "tabs.move": { const t = tabs.find(t => t.id === a)!; t.index = b.index; return t; }
    case "tabs.remove": tabs.splice(tabs.findIndex(t => t.id === a), 1); return;
    case "tabGroups.update": Object.assign(groups.get(a), b); return groups.get(a);
    case "tabGroups.query": return [...groups.values()];
    case "tabGroups.get": { const g = groups.get(a); if (!g) throw new Error("No group"); return g; }
    case "windows.getAll": return [{ id: 9, focused: false }];
  }
  throw new Error(`fake: ${path}`);
}

let bigText: string | undefined;
let pageAsks = "";                      // what the page's blocker check finds, such as "a password"
let focusedField = "email|email|email"; // type|autocomplete|name of the focused field
function cdpCall(tabId: number, method: string, params: any) {
  cdpLog.push({ tabId, method, params });
  const setsTitle = method === "Runtime.evaluate" ? /document\.title = ("(?:[^"\\]|\\.)*")/.exec(params.expression) : null;
  if (setsTitle) { const t = tabs.find(t => t.id === tabId)!; const old = t.title; t.title = JSON.parse(setsTitle[1]); return { result: { value: old } }; }
  if (method === "Runtime.evaluate" && params.expression.includes("input[type=password]")) return { result: { value: pageAsks } };
  if (method === "Runtime.evaluate" && params.expression.includes("document.activeElement")) return { result: { value: focusedField } };
  if (bigText && method === "Runtime.evaluate") return { result: { value: bigText } };
  if (method === "Accessibility.getFullAXTree") return { nodes: [
    { role: { value: "heading" }, name: { value: "Vendor signup" } },
    { role: { value: "textbox" }, name: { value: "Email" }, backendDOMNodeId: 41 },
    { role: { value: "button" }, name: { value: "Submit" }, backendDOMNodeId: 42 },
    { role: { value: "generic" }, name: { value: "" }, ignored: true },
  ] };
  if (method === "DOM.getBoxModel") return { model: { content: [100, 200, 140, 200, 140, 220, 100, 220] } };
  return {};
}

beforeAll(async () => {
  Bun.spawn([process.execPath, join(import.meta.dir, "../server/daemon.ts")], { env: { ...process.env }, stdout: "ignore", stderr: "inherit" });
  for (let i = 0; i < 50; i++) { await Bun.sleep(100); try { await fetch(`http://127.0.0.1:${PORT}/`); break; } catch {} }
  // A second Dia profile with no tabs connects first. Dia loads the extension in every profile.
  emptyProfile = new WebSocket(`ws://127.0.0.1:${PORT}/ws`, { headers: { Origin: "chrome-extension://fakeid" } } as any);
  emptyProfile.onmessage = e => {
    const { id, cmd, arg } = JSON.parse(String(e.data));
    const path = cmd === "call" ? arg[0] : cmd;
    emptyCalls.push(path);
    const empty: Record<string, any> = { "tabs.query": [], "tabGroups.query": [], "windows.getAll": [] };
    // Dia answers tabs.get for a tab of another profile too. Its window is not in this profile.
    const leaked = path === "tabs.get" ? tabs.find(t => t.id === arg[1][0]) : undefined;
    if (leaked) emptyProfile.send(JSON.stringify({ id, ok: true, res: leaked }));
    else if (path in empty) emptyProfile.send(JSON.stringify({ id, ok: true, res: empty[path] }));
    else emptyProfile.send(JSON.stringify({ id, ok: false, err: `No tab with id: ${JSON.stringify(arg?.[1]?.[0] ?? arg)}.` }));
  };
  await new Promise(r => (emptyProfile.onopen = r));
  emptyProfile.send(JSON.stringify({ event: "hello", version: "1.0.0", id: "fakeid" }));
  await Bun.sleep(50);
  ext = new WebSocket(`ws://127.0.0.1:${PORT}/ws`, { headers: { Origin: "chrome-extension://fakeid" } } as any);
  ext.onmessage = e => {
    const { id, cmd, arg } = JSON.parse(String(e.data));
    try {
      let res: any = "ok";
      if (cmd === "call") res = tabsCall(arg[0], arg[1]);
      else if (cmd === "cdp") res = cdpCall(arg[0], arg[1], arg[2]);
      else if (cmd === "version") res = "1.0.0";
      ext.send(JSON.stringify({ id, ok: true, res }));
    } catch (err: any) { ext.send(JSON.stringify({ id, ok: false, err: err.message })); }
  };
  await new Promise(r => (ext.onopen = r));
  ext.send(JSON.stringify({ event: "hello", version: "1.0.0", id: "fakeid" }));
  await Bun.sleep(100);
});

afterAll(async () => {
  ext?.close();
  emptyProfile?.close();
  try { await callTool("ping"); } catch {}
  Bun.spawnSync(["pkill", "-f", join(import.meta.dir, "../server/daemon.ts")]);
  rmSync(home, { recursive: true, force: true });
});

test("a web page cannot connect as the extension", async () => {
  const r = await fetch(`http://127.0.0.1:${PORT}/ws`, { headers: { Origin: "https://evil.test", Upgrade: "websocket", Connection: "Upgrade", "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==", "Sec-WebSocket-Version": "13" } });
  expect(r.status).toBe(403);
});

test("tabs_list shows tabs and which one the user is on", async () => {
  const list = await callTool("tabs_list", { query: "doc" });
  expect(list).toEqual([{ tabId: 1, title: "User's doc", url: "https://doc.test/", groupId: -1, userIsHere: true, windowId: 9 }]);
});

test("snapshot gives refs, and click hits the element's center", async () => {
  const snap = await callTool("snapshot", { tabId: 2 });
  expect(snap).toContain('heading "Vendor signup"');
  expect(snap).toContain('[e1] textbox "Email"');
  expect(snap).toContain('[e2] button "Submit"');
  cdpLog.length = 0;
  expect(await callTool("click", { tabId: 2, ref: "e2" })).toBe("clicked e2");
  const press = cdpLog.find(c => c.method === "Input.dispatchMouseEvent" && c.params.type === "mousePressed");
  expect(press.params).toMatchObject({ x: 120, y: 210, button: "left" });
});

test("type focuses the ref and inserts the text", async () => {
  await callTool("snapshot", { tabId: 2 });
  cdpLog.length = 0;
  await callTool("type", { tabId: 2, ref: "e1", text: "maria@northwind.test" });
  expect(cdpLog.map(c => c.method)).toEqual(["DOM.focus", "Runtime.evaluate", "Input.insertText"]);
  expect(cdpLog[0].params.backendNodeId).toBe(41);
  expect(cdpLog[2].params.text).toBe("maria@northwind.test");
  expect((await callTool("status")).lines[2].line).toBe('Typing in "Email"');
});

test("an agent cannot type into a password field", async () => {
  await callTool("snapshot", { tabId: 2 });
  focusedField = "password|current-password|pw";
  pageAsks = "a password";
  cdpLog.length = 0;
  await expect(callTool("type", { tabId: 2, ref: "e1", text: "hunter2" })).rejects.toThrow("Agents must not enter it");
  expect(cdpLog.some(c => c.method === "Input.insertText")).toBe(false);
  focusedField = "email|email|email";
  pageAsks = "";
  await callTool("wait_for_user", { tabId: 2, timeoutSec: 5 });
});

test("a sign-in page marks the tab as needing the user, and it clears when the page moves on", async () => {
  const { tabId } = await callTool("tab_open", { url: "https://app.test/" }, "claude-code");
  const groupId = tabs.find(t => t.id === tabId)!.groupId;
  pageAsks = "a password";
  const r = await callTool("navigate", { tabId, url: "https://app.test/login" }, "claude-code");
  expect(r.needsUser).toContain("The page asks for a password");
  expect(groups.get(groupId).title).toBe("Claude");
  expect((await callTool("status")).lines[tabId]).toEqual({ agent: "Claude", line: "Needs your password", needsYou: true });
  await callTool("snapshot", { tabId }, "claude-code");
  await expect(callTool("click", { tabId, ref: "e2" }, "claude-code")).rejects.toThrow("call wait_for_user");
  pageAsks = "";
  expect(await callTool("wait_for_user", { tabId, timeoutSec: 10 }, "claude-code")).toBe("the user is done; continue");
  expect((await callTool("status")).lines[tabId].needsYou).toBe(false);
});

test("an unknown ref tells the agent to snapshot again", async () => {
  await expect(callTool("click", { tabId: 2, ref: "e99" })).rejects.toThrow("Run snapshot again");
});

test("tab_open makes a background tab in the agent's own group", async () => {
  const r = await callTool("tab_open", { url: "https://new.test/" }, "claude-code");
  const tab = tabs.find(t => t.id === r.tabId)!;
  expect(tab.active).toBe(false);
  expect(tab.autoDiscardable).toBe(false);
  expect(groups.get(tab.groupId)).toMatchObject({ title: "Claude", color: "orange" });
  expect(tabs.find(t => t.id === 1)!.active).toBe(true);
});

test("work_on_tab wraps a loose tab, and finish puts it back", async () => {
  const before = { ...tabs.find(t => t.id === 2)! };
  const r = await callTool("work_on_tab", { tabId: 2 }, "codex");
  expect(r.mode).toBe("wrapped");
  expect(groups.get(tabs.find(t => t.id === 2)!.groupId).title).toBe("Codex");
  await callTool("finish", { tabId: 2 }, "codex");
  const after = tabs.find(t => t.id === 2)!;
  expect({ groupId: after.groupId, index: after.index }).toEqual({ groupId: before.groupId, index: before.index });
});

test("clicking OK on the debug bar stops agents until the user resumes", async () => {
  await callTool("snapshot", { tabId: 2 });
  ext.send(JSON.stringify({ event: "detach", tabId: 2, reason: "canceled_by_user" }));
  await Bun.sleep(100);
  await expect(callTool("snapshot", { tabId: 2 })).rejects.toThrow("Stopped: the user clicked OK");
  await callTool("resume");
  expect(await callTool("snapshot", { tabId: 2 })).toContain("[e2]");
});

test("handoff shows a card, and handoff_wait ends when the user presses the button", async () => {
  const h = await callTool("handoff", { message: "Solve the CAPTCHA on the Form tab" }, "claude-code");
  const page = await (await fetch(`http://127.0.0.1:${PORT}/handoff/${h.token}`)).text();
  expect(page).toContain("Solve the CAPTCHA on the Form tab");
  expect(await callTool("handoff_wait", { token: h.token, timeoutSec: 1 })).toBe("still waiting: the user has not finished");
  await fetch(`http://127.0.0.1:${PORT}/handoff/${h.token}/done`, { method: "POST", redirect: "manual" });
  expect(await callTool("handoff_wait", { token: h.token, timeoutSec: 2 })).toBe("user is done");
});

test("a tab in the user's group needs AgentHost, and says so", async () => {
  tabs.find(t => t.id === 1)!.groupId = 7;
  groups.set(7, { id: 7, title: "My project", color: "purple" });
  await expect(callTool("work_on_tab", { tabId: 1 })).rejects.toThrow("needs the AgentHost tweak");
  expect(groups.get(7).title).toBe("My project");
});

test("with two Dia profiles, tab calls go to the profile that has the tab", async () => {
  const list = await callTool("tabs_list");
  expect(list.map((t: any) => t.tabId)).toEqual(expect.arrayContaining([1, 2]));
  const opened = await callTool("tab_open", { url: "https://profile.test/" });
  expect(tabs.some(t => t.id === opened.tabId && t.url === "https://profile.test/")).toBe(true);
  emptyCalls.length = 0;
  await callTool("navigate", { tabId: 2, url: "https://form.test/again" });
  expect(emptyCalls.filter(c => c === "tabs.update" || c === "cdp" || c === "attach")).toEqual([]);
});

test("a tab that another profile also answers for goes to the profile whose window holds it", async () => {
  tabs.push({ id: 50, title: "Other space", url: "https://space.test/", groupId: -1, index: tabs.length, windowId: 9, active: false, status: "complete" });
  emptyCalls.length = 0;
  expect(await callTool("snapshot", { tabId: 50 })).toContain("[e2]");
  expect(emptyCalls.filter(c => c === "cdp" || c === "attach")).toEqual([]);
});

test("a large reply reaches the caller whole", async () => {
  const big = "x".repeat(300_000);
  cdpLog.length = 0;
  bigText = big;
  const text = await callTool("read_text", { tabId: 2, max: 400_000 });
  bigText = undefined;
  expect(text.length).toBe(big.length);
});

test("work_on_tab on a tab already in an agent group keeps it there", async () => {
  const { tabId } = await callTool("tab_open", { url: "https://again.test/" }, "claude-code");
  const groupId = tabs.find(t => t.id === tabId)!.groupId;
  const before = groups.size;
  const r = await callTool("work_on_tab", { tabId }, "claude-code");
  expect(r.agentGroup).toBe(groupId);
  expect(groups.size).toBe(before);
  expect(tabs.find(t => t.id === tabId)!.groupId).toBe(groupId);
});

// ---- a fake AgentHost: records the core commands the bridge sends for a tab's row ----
// Started last, so the tests above run without AgentHost, as before.
const hostCalls: any[] = [];
function startFakeHost(store?: (req: any) => any) {
  const server = Bun.listen({
    unix: join(home, "host.sock"),
    socket: {
      data(s, chunk) {
        for (const line of chunk.toString().split("\n").filter(Boolean)) {
          const req = JSON.parse(line);
          hostCalls.push(req);
          if (req.cmd === "pagecursor") cdpLog.push({ method: `host:pagecursor:${req.action}`, params: req });  // its order among the page input
          // A fake tab store (open_in_space tests) answers first. Its errors come back as Dia's errors.
          let own: any;
          try { own = store?.(req); } catch (e: any) { s.write(JSON.stringify({ id: req.id, ok: false, err: e.message }) + "\n"); continue; }
          if (own !== undefined) { s.write(JSON.stringify({ id: req.id, ok: true, res: own }) + "\n"); continue; }
          // Dia's own ids: the fake names a tab DIA-<Chromium id> and its content pane PANE-<Chromium id>.
          // diatab finds them by the pane's tabSessionID, which is the Chromium tab id.
          if (req.cmd === "diatab" && !tabs.some(t => t.id === req.chromeTabId)) { s.write(JSON.stringify({ id: req.id, ok: false, err: "no Dia tab holds that Chromium tab" }) + "\n"); continue; }
          if (req.cmd === "nest") {  // Dia's "New Group with Tab": the tab gets a new group inside its old one
            const t = tabs.find(t => `id:DIA-${t.id}` === req.tab);
            if (t) { const g = nextGroup++; groups.set(g, { id: g, title: "", color: "grey" }); t.groupId = g; }
          }
          const res = req.cmd === "diatab" ? { tab: `DIA-${req.chromeTabId}`, pane: `PANE-${req.chromeTabId}`, window: "WIN-A" }
            : req.cmd === "pagecursor" ? { shown: 1, flight: req.action === "hide" ? 0 : 0.05 } : { ok: true };
          s.write(JSON.stringify({ id: req.id, ok: true, res }) + "\n");
        }
      },
    },
  });
  return server;
}
const statusCalls = () => hostCalls.filter(c => c.cmd === "agentstatus");

test("the row signals are kept, and the done check of an agent's own tab ends with its group", async () => {
  const host = startFakeHost();
  try {
    const { tabId } = await callTool("tab_open", { url: "https://kept.test/" }, "claude-code");
    await callTool("navigate", { tabId, url: "https://kept.test/" }, "claude-code");
    await Bun.sleep(100);
    const acting = statusCalls().at(-1);
    expect(acting).toMatchObject({ keep: true, endWithGroup: false, set: { cursor: true, doneStickerCount: 0, isAgentUnread: false } });
    expect(acting.tab).toBe(`DIA-${tabId}`);  // found by the content pane's tabSessionID
    expect(acting.content).toBe(`PANE-${tabId}`);

    hostCalls.length = 0;
    await callTool("finish", { tabId }, "claude-code");
    await Bun.sleep(100);
    // The tab stays in the agent's group, so the core ends the done check when that group goes away.
    expect(statusCalls().at(-1)).toMatchObject({ keep: true, endWithGroup: true, set: { isAgentUnread: true, doneStickerCount: 1 } });

    // New work on the tab ends the done check.
    hostCalls.length = 0;
    await callTool("navigate", { tabId, url: "https://kept.test/next" }, "claude-code");
    await Bun.sleep(100);
    expect(statusCalls().at(-1)).toMatchObject({ keep: true, set: { cursor: true, isAgentUnread: false, doneStickerCount: 0 } });
  } finally { host.stop(true); }
});

test("finish on a wrapped tab keeps its done check after its agent group goes away", async () => {
  const host = startFakeHost();
  try {
    await callTool("work_on_tab", { tabId: 2 }, "codex");
    hostCalls.length = 0;
    await callTool("finish", { tabId: 2 }, "codex");
    await Bun.sleep(100);
    // finish removes the wrapping group itself, so the done check must not end with it.
    expect(statusCalls().at(-1)).toMatchObject({ keep: true, endWithGroup: false, set: { isAgentUnread: true, doneStickerCount: 1 } });
  } finally { host.stop(true); }
});

test("click and type move Dia's agent hand to the element first, and finish hides it", async () => {
  const host = startFakeHost();
  try {
    await callTool("snapshot", { tabId: 2 });
    cdpLog.length = 0;
    await callTool("click", { tabId: 2, ref: "e2" });
    const order = cdpLog.map(c => c.method);
    expect(order.indexOf("host:pagecursor:click")).toBeGreaterThanOrEqual(0);
    expect(order.indexOf("host:pagecursor:click")).toBeLessThan(order.findIndex((m, i) => m === "Input.dispatchMouseEvent" && cdpLog[i].params.type === "mousePressed"));
    expect(cdpLog.find(c => c.method === "host:pagecursor:click")!.params).toMatchObject({ tab: expect.stringMatching(/^DIA-/), x: 120, y: 210 });

    cdpLog.length = 0;
    await callTool("type", { tabId: 2, ref: "e1", text: "maria@northwind.test" });
    const typed = cdpLog.map(c => c.method);
    expect(typed.indexOf("host:pagecursor:type")).toBeLessThan(typed.indexOf("DOM.focus"));
    expect(cdpLog.find(c => c.method === "host:pagecursor:type")!.params).toMatchObject({ x: 120, y: 210 });

    hostCalls.length = 0;
    await callTool("finish", { tabId: 2 });
    expect(hostCalls.filter(c => c.cmd === "pagecursor").map(c => c.action)).toEqual(["hide"]);
  } finally { host.stop(true); }
});

test("two tabs with the same URL and title still get the right row", async () => {
  const host = startFakeHost();
  try {
    const a = await callTool("tab_open", { url: "https://twin.test/" }, "claude-code");
    const b = await callTool("tab_open", { url: "https://twin.test/" }, "claude-code");
    for (const id of [a.tabId, b.tabId]) tabs.find(t => t.id === id)!.title = "Twin";
    hostCalls.length = 0;
    // The hand cursor (cursor: true) is the signal of the tab that acts now. A delayed signal of the
    // other tab can arrive in between, so this checks the acting call, not the last call.
    const acting = (from = 0) => statusCalls().slice(from).filter(c => c.set?.cursor === true).map(c => c.tab);
    await callTool("navigate", { tabId: b.tabId, url: "https://twin.test/" }, "claude-code");
    await Bun.sleep(100);
    expect(new Set(acting())).toEqual(new Set([`DIA-${b.tabId}`]));
    const mark = statusCalls().length;
    await callTool("navigate", { tabId: a.tabId, url: "https://twin.test/" }, "claude-code");
    await Bun.sleep(100);
    expect(new Set(acting(mark))).toEqual(new Set([`DIA-${a.tabId}`]));
    // The lookup never asks for titles and never changes the page title.
    expect([...new Set(hostCalls.filter(c => c.cmd === "diatab").map(c => c.chromeTabId))].sort()).toEqual([a.tabId, b.tabId].sort());
    expect(hostCalls.some(c => c.cmd === "spacetabs" || c.cmd === "tabstate")).toBe(false);
    expect(cdpLog.some(c => c.method === "Runtime.evaluate" && String(c.params?.expression).includes("document.title"))).toBe(false);
  } finally { host.stop(true); }
});

test("row commands name the tab by its Dia id, never by its title", async () => {
  const host = startFakeHost();
  try {
    hostCalls.length = 0;
    // A user's tab in the user's group: work_on_tab nests an agent group (nest), sets its icon (icon), and finish separates it (run).
    const user: Tab = { id: nextTab++, title: "Same title", url: "https://same.test/", groupId: 7, index: tabs.length, windowId: 9, active: false, status: "complete" };
    tabs.push(user);
    groups.set(7, { id: 7, title: "My project", color: "purple" });
    const w = await callTool("work_on_tab", { tabId: user.id }, "claude-code");
    expect(w.mode).toBe("nested");
    await callTool("finish", { tabId: user.id }, "claude-code");
    const opened = await callTool("tab_open", { url: "https://same.test/" }, "claude-code");
    tabs.find(t => t.id === opened.tabId)!.title = "Same title";
    await Bun.sleep(600);  // the group icon of a new agent group follows 400 ms later
    await callTool("sidebar_menu", { kind: "tab", tabId: opened.tabId }, "claude-code");
    await callTool("group_icon", { tabId: opened.tabId }, "claude-code");
    await callTool("group_icon_names", { tabId: opened.tabId }, "claude-code");
    const rowCmds = hostCalls.filter(c => ["nest", "run", "items", "icon", "iconnames"].includes(c.cmd));
    expect(new Set(rowCmds.map(c => c.cmd))).toEqual(new Set(["nest", "run", "items", "icon", "iconnames"]));
    expect(rowCmds.find(c => c.cmd === "nest").tab).toBe(`id:DIA-${user.id}`);
    expect(rowCmds.find(c => c.cmd === "run")).toMatchObject({ tab: `id:DIA-${user.id}`, item: "Separate Tabs" });
    // Every call that names a tab uses a Dia tab id: no title anywhere.
    for (const c of hostCalls.filter(c => "tab" in c)) {
      expect(String(c.tab)).toMatch(/^(id:)?DIA-\d+$/);
      expect(String(c.tab)).not.toContain("Same title");
    }
  } finally { host.stop(true); }
});

test("a row command refuses when Dia has no tab for the Chromium tab", async () => {
  const host = startFakeHost();
  try {
    await expect(callTool("group_icon", { tabId: 999999 }, "claude-code")).rejects.toThrow("Dia has no tab for tab 999999");
  } finally { host.stop(true); }
});

// ---- a fake Dia tab store: the user's window shows Work; the space Second is hidden ----
// Dia's own tab ids are strings. A pane gets a Chromium page (tabSessionID) on the second look after
// bgtab, as Dia loads a background tab a moment later. The Chromium window of Second is 12.
function fakeStore() {
  const second = [{ id: "SLEEP-1", url: "https://sleep.test/", panes: [{ pane: "OLD-P", tabSessionID: null as number | null }] }];
  let looks = 0, n = 0;
  const find = (id: string) => second.find(t => t.id === id);
  const handler = (req: any): any => {
    switch (req.cmd) {
      case "spacetabs": return [
        { window: "WIN-A", space: "Work", shown: true, windowNumber: 1, tabs: tabs.filter(t => t.windowId === 9).map(t => ({ id: `DIA-${t.id}`, url: t.url })) },
        { window: "WIN-A", space: "Second", shown: false, windowNumber: 1, tabs: second.map(t => ({ id: t.id, url: t.url, pinned: false, favorite: false })) }];
      case "bgtab": {
        const id = `CARRIER-${++n}`, pane = `PANE-${n}`;
        second.splice(req.index, 0, { id, url: req.url, panes: [{ pane, tabSessionID: null }] });
        looks = 0;
        return { tab: id, pane, space: req.space };
      }
      case "tabpanes": {
        const t = find(req.tab);
        if (!t) throw new Error("no such tab in that controller");
        const p = t.panes.find(p => p.tabSessionID == null && p.pane.startsWith("PANE-"));
        if (p && ++looks >= 2) {  // Dia made the page: a Chromium tab in Second's window
          const c: Tab = { id: nextTab++, title: t.url, url: t.url, groupId: -1, index: 0, windowId: 12, active: false, status: "complete" };
          tabs.push(c); p.tabSessionID = c.id;
        }
        return { tab: t.id, panes: t.panes };
      }
      case "movecontent": {
        const from = second.find(t => t.panes.some(p => p.pane === req.pane))!, to = find(req.tab)!;
        to.panes.unshift(...from.panes.splice(0));
        if (req.closeTab) second.splice(second.findIndex(t => t.id === req.closeTab), 1);
        return { moved: true, closedTab: req.closeTab };
      }
      case "closepanes": for (const t of second) t.panes = t.panes.filter(p => !req.panes.includes(p.pane)); return { closed: req.panes };
      case "flushtabs": return { flushed: true };
      case "diatab": {
        for (const t of second) for (const p of t.panes) if (p.tabSessionID === req.chromeTabId) return { tab: t.id, pane: p.pane, window: "WIN-A" };
        return undefined;
      }
    }
    return undefined;
  };
  return { second, handler };
}

test("open_in_space wakes a sleeping tab of a hidden space in place, with no extra row and no space switch", async () => {
  const store = fakeStore();
  const host = startFakeHost(store.handler);
  try {
    hostCalls.length = 0;
    const r = await callTool("open_in_space", { diaTabId: "SLEEP-1" }, "claude-code");
    expect(r.where).toBe("your tab, loaded in place");
    expect(tabs.find(t => t.id === r.tabId)).toMatchObject({ windowId: 12, url: "https://sleep.test/" });
    // One row in Second: the user's tab, with the loaded pane only. The carrier is gone.
    expect(store.second.map(t => t.id)).toEqual(["SLEEP-1"]);
    expect(store.second[0].panes).toEqual([{ pane: "PANE-1", tabSessionID: r.tabId }]);
    const cmds = hostCalls.map(c => c.cmd);
    expect(cmds.filter(c => ["bgtab", "movecontent", "closepanes", "flushtabs", "createtab"].includes(c))).toEqual(["bgtab", "movecontent", "closepanes", "flushtabs"]);
    expect(hostCalls.find(c => c.cmd === "bgtab")).toMatchObject({ window: "WIN-A", forTab: "SLEEP-1", space: "Second", url: "https://sleep.test/", index: 1 });
    expect(hostCalls.find(c => c.cmd === "movecontent")).toMatchObject({ pane: "PANE-1", tab: "SLEEP-1", closeTab: "CARRIER-1" });
    expect(hostCalls.find(c => c.cmd === "closepanes")).toMatchObject({ panes: ["OLD-P"], behavior: 0 });
    // Nothing that shows a space or covers the window.
    expect(cmds.some(c => /cover|shownwindow|agentspace|select/.test(c))).toBe(false);

    // The second call finds the page that is now loaded and makes no new tab.
    hostCalls.length = 0;
    const again = await callTool("open_in_space", { diaTabId: "SLEEP-1" }, "claude-code");
    expect(again).toMatchObject({ tabId: r.tabId, where: "your tab, already loaded" });
    expect(hostCalls.some(c => c.cmd === "bgtab")).toBe(false);

    // The agent's row signals go to the user's own Dia tab id.
    hostCalls.length = 0;
    await callTool("navigate", { tabId: r.tabId, url: "https://sleep.test/" }, "claude-code");
    await Bun.sleep(100);
    expect(statusCalls().at(-1)).toMatchObject({ tab: "SLEEP-1", keep: true });
  } finally { host.stop(true); }
});

test("open_in_space with space and url makes a background tab in a hidden space, in the agent's group", async () => {
  const store = fakeStore();
  const host = startFakeHost(store.handler);
  try {
    hostCalls.length = 0;
    const r = await callTool("open_in_space", { space: "Second", url: "https://new.test/" }, "claude-code");
    expect(r).toMatchObject({ space: "Second", where: "new tab in the agent's group", url: "https://new.test/", diaTabId: "CARRIER-1" });
    const t = tabs.find(t => t.id === r.tabId)!;
    expect(t.windowId).toBe(12);
    expect(groups.get(t.groupId)).toMatchObject({ title: "Claude", color: "orange" });
    expect(t.autoDiscardable).toBe(false);
    // Dia's own tab, after the user's tabs of Second; no carrier move and no space switch.
    expect(store.second.map(x => x.id)).toEqual(["SLEEP-1", "CARRIER-1"]);
    expect(hostCalls.find(c => c.cmd === "bgtab")).toMatchObject({ window: "WIN-A", forTab: "SLEEP-1", space: "Second", url: "https://new.test/", index: 1 });
    const cmds = hostCalls.map(c => c.cmd);
    expect(cmds.some(c => /cover|shownwindow|agentspace|movecontent|closepanes|select/.test(c))).toBe(false);
    expect(cmds).toContain("flushtabs");
  } finally { host.stop(true); }
});
