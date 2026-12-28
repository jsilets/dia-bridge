// dia-browser-use extension: runs tab, group, window and CDP commands for the local dia-browser-use daemon.
// It connects out to ws://127.0.0.1:8765/ws. The daemon accepts only chrome-extension:// origins,
// so web pages cannot drive it.
// The file name carries the version (sw-<version>.js), and a new version needs a new file name.
// Dia keeps running the script it registered for a URL, even after the extension's version changes.
const VERSION = '1.4.0';
let ws;
const events = [];

function send(msg) { if (ws && ws.readyState === 1) ws.send(JSON.stringify(msg)); }

chrome.debugger.onDetach.addListener((src, reason) => send({ event: 'detach', tabId: src.tabId, reason }));
chrome.tabs.onRemoved.addListener(tabId => send({ event: 'tabRemoved', tabId }));
// Network and console events go to the daemon, which keeps the newest ones for read_network and read_console.
// A tab sends them only after the daemon turns the domain on (Network at attach, Runtime and Log at the first read_console).
const FORWARD = new Set(['Network.requestWillBeSent', 'Network.responseReceived', 'Network.loadingFinished', 'Network.loadingFailed',
  'Runtime.consoleAPICalled', 'Runtime.exceptionThrown', 'Log.entryAdded']);
chrome.debugger.onEvent.addListener((src, method, params) => { if (src.tabId && FORWARD.has(method)) send({ event: 'cdp', tabId: src.tabId, method, params }); });

// Only these namespaces are reachable with `call`. No storage, cookies, history or downloads.
const CALLABLE = new Set(['tabs', 'tabGroups', 'windows']);

const H = {
  hello: () => ({ version: VERSION, id: chrome.runtime.id }),
  version: () => VERSION,
  call: async ([path, args]) => {
    const [ns, fn, ...rest] = path.split('.');
    if (!CALLABLE.has(ns) || rest.length || typeof chrome[ns]?.[fn] !== 'function') throw new Error(`not callable: ${path}`);
    return chrome[ns][fn](...(args || []));
  },
  attach: async tabId => {
    try { await chrome.debugger.attach({ tabId }, '1.3'); }
    catch (e) { if (!String(e.message || e).includes('Another debugger')) throw e; }
    await chrome.debugger.sendCommand({ tabId }, 'Emulation.setFocusEmulationEnabled', { enabled: true });
    return 'ok';
  },
  detach: tabId => chrome.debugger.detach({ tabId }).then(() => 'ok', () => 'ok'),
  cdp: ([tabId, method, params]) => chrome.debugger.sendCommand({ tabId }, method, params || {}),
  ui: async s => { await setUi(s); return { inUse, painted }; },
  // No `reload`: chrome.runtime.reload() turns this command-line extension into a plain unpacked one,
  // and Dia then disables it, because developer mode is off. Relaunch Dia to load new files.
};

// The old test handlers, so scripts from the research keep working.
Object.assign(H, {
  query: q => chrome.tabs.query(q || {}),
  getTab: id => chrome.tabs.get(id),
  ungroup: ids => chrome.tabs.ungroup(ids).then(() => 'ok'),
  move: ([ids, p]) => chrome.tabs.move(ids, p),
  groupInto: ([ids, groupId]) => chrome.tabs.group({ tabIds: ids, groupId }),
  newGroup: ([ids, title, color]) => chrome.tabs.group({ tabIds: ids }).then(g => chrome.tabGroups.update(g, { title, color: color || 'grey' })),
  groupGet: id => chrome.tabGroups.get(id),
  groupUpdate: ([id, p]) => chrome.tabGroups.update(id, p),
  groupQuery: () => chrome.tabGroups.query({}),
  windows: () => chrome.windows.getAll({ populate: true }),
  createTab: a => chrome.tabs.create(a),
  updateTab: ([id, p]) => chrome.tabs.update(id, p),
  closeTab: id => chrome.tabs.remove(id),
});

// ---------- toolbar icon: standby or in use ----------
// Two states only. Standby: no agent holds a tab. In use: at least one agent holds a tab. Each tab row
// shows what its agent does, so the icon shows no count, no animation and no badge.
// The icon is Dia's own app icon with Dia's agent hand. Standby is the same picture in grey.
let inUse = false, painted = '';
// The icon goes to Dia as image data, not as a file path: Dia kept showing an old picture for a path
// (measured: the standby path showed the in-use picture). Each image is read once per state.
const images = {};
async function imageFor(st) {
  if (!images[st]) images[st] = Promise.all([16, 32].map(async z => {
    const blob = await (await fetch(chrome.runtime.getURL(`icons/${st}-${z}.png`))).blob();
    const bmp = await createImageBitmap(blob), c = new OffscreenCanvas(z, z), g = c.getContext('2d');
    g.drawImage(bmp, 0, 0, z, z);
    return [z, g.getImageData(0, 0, z, z)];
  })).then(Object.fromEntries);
  return images[st];
}
async function paint() {
  const st = inUse ? 'inuse' : 'standby';
  try { await chrome.action.setIcon({ imageData: await imageFor(st) }); painted = st; } catch (e) { painted = `error: ${e?.message || e}`; }
  chrome.action.setBadgeText({ text: '' });
  chrome.action.setTitle({ title: inUse ? 'dia-browser-use: in use' : 'dia-browser-use: standby' });
}
// The daemon sends {mode: "inuse" | "standby"} when it changes, and once at connect.
function setUi(next) { inUse = next?.mode === 'inuse'; return paint(); }
paint();

// ---------- the toolbar list ----------
// popup.html asks the daemon for the agent tabs and sends "Take over" and "Stop" through this worker,
// over the same socket. The daemon answers with {panel: rid, ok, res | err}.
const panelWaits = new Map();
let panelSeq = 0;
function askDaemon(req) {
  return new Promise(resolve => {
    if (!ws || ws.readyState !== 1) return resolve({ ok: false, err: 'The dia-browser-use daemon is not running.' });
    const rid = ++panelSeq;
    const timer = setTimeout(() => { panelWaits.delete(rid); resolve({ ok: false, err: 'The daemon did not answer.' }); }, 20000);
    panelWaits.set(rid, r => { clearTimeout(timer); resolve(r); });
    send({ event: 'panel', rid, op: req.op, tabId: req.tabId });
  });
}
chrome.runtime.onMessage.addListener((req, sender, reply) => {
  if (sender.id !== chrome.runtime.id || !req?.panel) return false;
  askDaemon({ op: req.panel, tabId: req.tabId }).then(reply);
  return true;
});

function connect() {
  if (ws && ws.readyState < 2) return;
  ws = new WebSocket('ws://127.0.0.1:8765/ws');
  ws.onopen = async () => send({ event: 'hello', ...(await H.hello()) });
  ws.onmessage = async e => {
    const msg = JSON.parse(e.data);
    if (msg.panel !== undefined) { const p = panelWaits.get(msg.panel); panelWaits.delete(msg.panel); p?.(msg); return; }
    const { id, cmd, arg } = msg;
    try {
      if (!Object.hasOwn(H, cmd)) throw new Error(`unknown cmd ${cmd}`);
      send({ id, ok: true, res: await H[cmd](arg) });
    } catch (err) { send({ id, ok: false, err: String(err?.message || err) }); }
  };
  ws.onclose = () => setTimeout(connect, 1000);
}
chrome.alarms.create('keep', { periodInMinutes: 0.5 });
chrome.alarms.onAlarm.addListener(connect);
chrome.runtime.onInstalled.addListener(connect);
chrome.runtime.onStartup.addListener(connect);
connect();
