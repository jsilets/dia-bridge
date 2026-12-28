// The toolbar list: every tab an agent holds, with "Take over" and "Stop".
// The worker relays each request to the dia-browser-use daemon, which owns the agent state.
const list = document.getElementById('tabs');
const errors = new Map();   // tabId -> the last error for that row
let busy = null;            // the tabId of the row whose action runs now

const ask = (panel, tabId) => chrome.runtime.sendMessage({ panel, tabId });

function row(t) {
  const li = document.createElement('li');
  if (t.needsYou) li.className = 'need';
  if (t.hidden) li.title = `Works in the background${t.space ? ` in ${t.space}` : ''}`;
  const fav = t.favIconUrl ? document.createElement('img') : letter(t.host);
  fav.classList.add('fav');
  if (t.favIconUrl) { fav.src = t.favIconUrl; fav.alt = ''; fav.onerror = () => fav.replaceWith(letter(t.host)); }
  const title = document.createElement('div');
  title.className = 'title';
  title.textContent = t.title;
  const line = document.createElement('div');
  line.className = 'line';
  const who = document.createElement('b');
  who.textContent = t.agent;
  line.append(who, t.line || (t.hidden ? `Working in the background${t.space ? ` in ${t.space}` : ''}` : 'Working'));
  const acts = document.createElement('div');
  acts.className = 'acts';
  const stop = button('Stop', '', () => act('stop', t.tabId));
  const take = button('Take over', 'take', () => act('takeover', t.tabId));
  stop.title = t.hidden ? 'End the agent’s work and close this background tab' : 'End the agent’s work and keep the tab';
  take.title = t.hidden ? `Move this tab into ${t.space || 'its space'} and show it` : 'Show this tab and end the agent’s work in it';
  if (busy !== null) { stop.disabled = take.disabled = true; }
  acts.append(stop, take);
  li.append(fav, title, acts, line);
  if (errors.has(t.tabId)) {
    const err = document.createElement('div');
    err.className = 'err';
    err.textContent = errors.get(t.tabId);
    li.append(err);
  }
  return li;
}

// With work in a space the user is not looking at, the list shows a heading for each space.
// The order stays as the daemon sends it, so a space with a tab that needs the user comes first.
function grouped(tabs) {
  if (tabs.every(t => t.here !== false)) return tabs.map(row);
  const order = [];
  for (const t of tabs) if (!order.includes(t.space)) order.push(t.space);
  return order.flatMap(space => {
    const these = tabs.filter(t => t.space === space);
    const head = document.createElement('li');
    head.className = 'space';
    head.textContent = space || 'Another space';
    if (these[0].here !== false) { const s = document.createElement('span'); s.textContent = 'You are here'; head.append(s); }
    return [head, ...these.map(row)];
  });
}

// A page with no favicon shows the first letter of its host.
function letter(host) {
  const d = document.createElement('div');
  d.className = 'fav letter';
  d.textContent = (host || '?').replace(/^www\./, '')[0].toUpperCase();
  return d;
}

function button(text, cls, onclick) {
  const b = document.createElement('button');
  b.textContent = text;
  if (cls) b.className = cls;
  b.onclick = onclick;
  return b;
}

async function act(op, tabId) {
  busy = tabId;
  errors.delete(tabId);
  await refresh();
  const r = await ask(op, tabId);
  busy = null;
  if (!r?.ok) errors.set(tabId, r?.err || 'That did not work.');
  else if (op === 'takeover') return window.close();
  await refresh();
}

async function refresh() {
  const r = await ask('list');
  const note = document.getElementById('note');
  const tabs = r?.ok ? r.res.tabs : [];
  note.hidden = r?.ok ? !r.res.stopped : false;
  note.textContent = r?.ok ? 'Agents are stopped. Run dia-browser-use resume to let them run again.' : (r?.err || 'The dia-browser-use daemon is not running.');
  const inUse = tabs.length > 0;
  document.getElementById('state').textContent = inUse ? 'In use' : 'Standby';
  document.getElementById('icon').src = inUse ? 'icons/inuse-32.png' : 'icons/standby-32.png';
  document.getElementById('empty').hidden = inUse || !r?.ok;
  // Redraw only when something changed. A redraw replaces the buttons, and a click on a replaced button is lost.
  const drawn = JSON.stringify([tabs, busy, [...errors]]);
  if (drawn === lastDrawn) return;
  lastDrawn = drawn;
  list.replaceChildren(...grouped(tabs));
}
let lastDrawn = '';

refresh();
setInterval(() => { if (busy === null) refresh(); }, 1000);
