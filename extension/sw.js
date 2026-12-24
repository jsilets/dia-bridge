// dia-bridge extension: runs tab, group, window and CDP commands for the local dia-bridge daemon.
// It connects out to ws://127.0.0.1:8765/ws. The daemon accepts only chrome-extension:// origins,
// so web pages cannot drive it.
const VERSION = '1.1.0';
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

// ---------- toolbar logo: the agent indicator ----------
// The logo is a hexagon with three dots. idle: grey and still. working: violet, the dots orbit,
// the badge counts agents. need: amber pulse with "!". done: a green check, then idle.
const COLOR = { idle: '#8d8a96', working: '#8b7cff', need: '#ffb547', done: '#4cd68a' };
let ui = { mode: 'idle', count: 0 }, frame = 0, timer = null;

function drawLogo(size, mode, t) {
  const c = new OffscreenCanvas(size, size), g = c.getContext('2d');
  const k = size / 24, col = COLOR[mode];
  g.scale(k, k);
  const pulse = mode === 'need' ? 1 + 0.12 * Math.sin(t * 5.7) : 1;
  g.translate(12, 12); g.scale(pulse, pulse); g.translate(-12, -12);
  g.strokeStyle = col; g.fillStyle = col; g.lineWidth = 1.9; g.lineJoin = 'round';
  g.beginPath(); [[12, 2.2], [20.5, 7.1], [20.5, 16.9], [12, 21.8], [3.5, 16.9], [3.5, 7.1]].forEach(([x, y], i) => i ? g.lineTo(x, y) : g.moveTo(x, y));
  g.closePath(); g.stroke();
  if (mode === 'done') {
    g.lineWidth = 2.2; g.lineCap = 'round'; g.beginPath(); g.moveTo(8, 12.4); g.lineTo(10.6, 15); g.lineTo(16, 9.6); g.stroke();
  } else {
    const a0 = mode === 'working' ? t * 2.6 : -Math.PI / 2;
    for (let i = 0; i < 3; i++) {
      const a = a0 + i * 2 * Math.PI / 3;
      g.beginPath(); g.arc(12 + 3.4 * Math.cos(a), 12 + 3.4 * Math.sin(a), 1.75, 0, 2 * Math.PI); g.fill();
    }
  }
  return g.getImageData(0, 0, size, size);
}
function paint() {
  const t = frame++ / 12;
  chrome.action.setIcon({ imageData: { 16: drawLogo(16, ui.mode, t), 32: drawLogo(32, ui.mode, t) } }).catch(() => {});
}
function setUi(next) {
  const prev = ui.mode; ui = { ...ui, ...next };
  const badge = ui.mode === 'need' ? '!' : ui.mode === 'working' && ui.count > 1 ? String(ui.count) : '';
  chrome.action.setBadgeText({ text: badge });
  chrome.action.setBadgeBackgroundColor({ color: COLOR[ui.mode] });
  chrome.action.setTitle({ title: ui.mode === 'idle' ? 'dia-bridge: no agents working' : ui.mode === 'need' ? 'dia-bridge: an agent needs you' : ui.mode === 'done' ? 'dia-bridge: done' : `dia-bridge: ${ui.count} agent${ui.count === 1 ? '' : 's'} working` });
  clearInterval(timer); timer = null;
  if (ui.mode === 'working' || ui.mode === 'need') timer = setInterval(paint, 1000 / 12);
  if (ui.mode === 'done') setTimeout(() => ui.mode === 'done' && setUi({ mode: 'idle', count: 0 }), 2000);
  paint();
}
setUi({ mode: 'idle' });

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
