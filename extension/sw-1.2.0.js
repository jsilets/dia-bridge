// dia-bridge extension: runs tab, group, window and CDP commands for the local dia-bridge daemon.
// It connects out to ws://127.0.0.1:8765/ws. The daemon accepts only chrome-extension:// origins,
// so web pages cannot drive it.
// The file name carries the version (sw-<version>.js), and a new version needs a new file name.
// Dia keeps running the script it registered for a URL, even after the extension's version changes.
const VERSION = '1.2.0';
let ws;
const events = [];

function send(msg) { if (ws && ws.readyState === 1) ws.send(JSON.stringify(msg)); }

chrome.debugger.onDetach.addListener((src, reason) => send({ event: 'detach', tabId: src.tabId, reason }));
chrome.tabs.onRemoved.addListener(tabId => send({ event: 'tabRemoved', tabId }));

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
  ui: s => { setUi(s); return 'ok'; },
  // Shows one of the candidate icon sets in icons/options/, so each can be seen in the real toolbar.
  iconSet: name => { if (!/^m[1-4]$/.test(name)) throw new Error('unknown icon set'); iconSet = name; paint(); return 'ok'; },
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
// The icon is Dia's own mark and Dia's agent hand. Candidate sets sit in icons/options/ (m1 to m4).
let iconSet = 'm2', inUse = false;
function paint() {
  const st = inUse ? 'inuse' : 'standby';
  chrome.action.setIcon({ path: { 16: `icons/options/${iconSet}-${st}-16.png`, 32: `icons/options/${iconSet}-${st}-32.png` } }).catch(() => {});
  chrome.action.setBadgeText({ text: '' });
  chrome.action.setTitle({ title: inUse ? 'dia-bridge: in use' : 'dia-bridge: standby' });
}
// The daemon sends {mode, count}; any mode but idle means an agent holds a tab.
function setUi(next) { inUse = !!next && next.mode !== 'idle'; paint(); }
paint();

function connect() {
  if (ws && ws.readyState < 2) return;
  ws = new WebSocket('ws://127.0.0.1:8765/ws');
  ws.onopen = async () => send({ event: 'hello', ...(await H.hello()) });
  ws.onmessage = async e => {
    const { id, cmd, arg } = JSON.parse(e.data);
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
