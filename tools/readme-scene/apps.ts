// Two more sample apps for the demo. Both are made up and run only on localhost.
// Acme Console: the store listing for an app release. Acme Cloud: deploy settings, with a one-time code on save.
const CONSOLE_ICON = "data:image/svg+xml,%3Csvg%20xmlns%3D%22http%3A//www.w3.org/2000/svg%22%20viewBox%3D%220%200%2032%2032%22%3E%3Crect%20width%3D%2232%22%20height%3D%2232%22%20rx%3D%228%22%20fill%3D%22%232f6bff%22/%3E%3Crect%20x%3D%229%22%20y%3D%227%22%20width%3D%2214%22%20height%3D%2218%22%20rx%3D%223%22%20fill%3D%22none%22%20stroke%3D%22%23fff%22%20stroke-width%3D%222.5%22/%3E%3Cpath%20d%3D%22M13%2021h6%22%20stroke%3D%22%23fff%22%20stroke-width%3D%222.5%22%20stroke-linecap%3D%22round%22/%3E%3C/svg%3E";
const CLOUD_ICON = "data:image/svg+xml,%3Csvg%20xmlns%3D%22http%3A//www.w3.org/2000/svg%22%20viewBox%3D%220%200%2032%2032%22%3E%3Crect%20width%3D%2232%22%20height%3D%2232%22%20rx%3D%228%22%20fill%3D%22%23111827%22/%3E%3Cpath%20d%3D%22M16%208l9%2016H7z%22%20fill%3D%22%23fff%22/%3E%3C/svg%3E";
const esc = (s: string) => s.replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]!));

const shell = (title: string, product: string, side: string, body: string, accent: string) => new Response(`<!doctype html><html><head><meta charset="utf-8">
<title>${title} · ${product}</title><link rel="icon" href="${product === 'Acme Cloud' ? CLOUD_ICON : CONSOLE_ICON}"><meta name="viewport" content="width=device-width">
<style>
:root{--ink:#16181d;--mute:#667085;--line:#e4e6eb;--bg:#f5f6f8;--acc:${accent}}
*{box-sizing:border-box}body{margin:0;font:14px/1.5 -apple-system,system-ui,sans-serif;color:var(--ink);background:var(--bg);display:grid;grid-template-columns:210px 1fr;min-height:100vh}
aside{background:#fff;border-right:1px solid var(--line);padding:18px 14px}
.logo{display:flex;gap:9px;align-items:center;font-weight:700;font-size:15px;margin:0 6px 22px}
.logo i{width:22px;height:22px;border-radius:6px;background:var(--acc)}
aside a{display:block;padding:6px 10px;border-radius:7px;color:var(--mute);text-decoration:none}
aside a.on{background:#f0f1f4;color:var(--ink);font-weight:600}aside h6{margin:18px 10px 6px;font-size:12px;color:var(--mute);font-weight:500}
main{padding:28px 36px;max-width:820px}
.crumb{color:var(--mute);font-size:13px;margin-bottom:6px}h1{font-size:24px;margin:0 0 4px;letter-spacing:-.02em}
.sub{color:var(--mute);margin:0 0 22px}
.card{background:#fff;border:1px solid var(--line);border-radius:12px;padding:20px;margin-bottom:16px}
.card h2{font-size:15px;margin:0 0 12px}
label{display:grid;gap:6px;font-weight:600;font-size:13px;margin-bottom:14px}label small{font-weight:400;color:var(--mute)}
input,select,textarea{font:inherit;padding:8px 10px;border:1px solid #d5d8de;border-radius:8px;background:#fff;font-weight:400}
textarea{min-height:120px;resize:vertical}
.btn{background:var(--acc);color:#fff;border:0;border-radius:8px;padding:9px 16px;font:inherit;font-weight:600;cursor:pointer}
.btn.ghost{background:#fff;color:var(--ink);border:1px solid #d5d8de}.btn[disabled]{opacity:.45;cursor:not-allowed}
.bar{display:flex;gap:10px;justify-content:flex-end}
.shots{display:flex;gap:10px}.shots div{width:74px;height:150px;border-radius:12px;background:linear-gradient(160deg,#dfe3ff,#f6f0ff);border:1px solid var(--line)}
.ok{background:#ecfdf3;color:#067647;border:1px solid #abefc6;border-radius:10px;padding:12px 14px;margin-bottom:16px;font-weight:600}
table{width:100%;border-collapse:collapse}td,th{text-align:left;padding:9px 8px;border-top:1px solid var(--line)}th{color:var(--mute);font-weight:500;font-size:12px;border-top:0}
code{font:12.5px ui-monospace,monospace}.pill{font-size:12px;padding:2px 8px;border-radius:99px;background:#f0f1f4}
.row3{display:grid;grid-template-columns:1fr 1fr 140px;gap:10px}
</style></head><body><aside><div class="logo"><i></i>${product}</div>${side}</aside><main>${body}</main></body></html>`,
  { headers: { "content-type": "text/html; charset=utf-8" } });

// Acme Console: one release, saved in memory.
const release = { version: "2.4", whatsNew: "", keywords: "notes, team notes", support: "", promo: "", saved: 0 };
const consoleSide = `<a href="#">Apps</a><h6>Acme Notes</h6><a href="#">App information</a><a href="#">Pricing</a><a class="on" href="/console/release">Version 2.4</a><a href="#">Reviews</a><a href="#">Analytics</a>`;
function consolePage(u: URL) {
  const saved = release.saved ? `<div class="ok">Draft saved. Version 2.4 is not submitted yet.</div>` : "";
  return shell("Version 2.4", "Acme Console", consoleSide, `<div class="crumb">Acme Notes · iOS</div><h1>Version 2.4</h1><p class="sub">Prepare for submission</p>${saved}
  <form method="post" action="/console/release">
  <div class="card"><h2>Screenshots</h2><div class="shots"><div></div><div></div><div></div></div></div>
  <div class="card"><h2>Version information</h2>
    <label>Promotional text <small>Shown above the description. You can change it at any time.</small><input name="promo" value="${esc(release.promo)}"></label>
    <label>What's new in this version<textarea name="whatsNew">${esc(release.whatsNew)}</textarea></label>
    <label>Keywords <small>Separate keywords with commas.</small><input name="keywords" value="${esc(release.keywords)}"></label>
    <label>Support URL<input name="support" type="url" value="${esc(release.support)}" placeholder="https://"></label>
  </div>
  <div class="bar"><button class="btn ghost" type="submit">Save draft</button><button class="btn" type="button" disabled>Submit for review</button></div>
  </form>`, "#2f6bff");
}
export async function consoleRoute(req: Request, u: URL) {
  if (req.method === "POST") {
    const f = await req.formData();
    for (const k of ["promo", "whatsNew", "keywords", "support"] as const) release[k] = String(f.get(k) ?? "");
    release.saved = Date.now();
    return new Response(null, { status: 303, headers: { location: "/console/release" } });
  }
  return consolePage(u);
}

// Acme Cloud: project settings. Saving production settings asks for a one-time code.
const project = { region: "Washington, D.C. (iad1)", vars: [["NODE_ENV", "production", "Production"], ["DATABASE_URL", "••••••••••••", "All"]] as string[][], pending: null as null | { region: string; vars: string[][] } };
const cloudSide = `<h6>Projects</h6><a class="on" href="/cloud">web</a><a href="#">api</a><a href="#">docs</a><h6>Team</h6><a href="#">Members</a><a href="#">Billing</a>`;
function cloudPage() {
  const rows = project.vars.map(v => `<tr><td><code>${esc(v[0])}</code></td><td><code>${esc(v[1])}</code></td><td><span class="pill">${esc(v[2])}</span></td></tr>`).join("");
  const regions = ["Washington, D.C. (iad1)", "Frankfurt (fra1)", "Tokyo (hnd1)", "São Paulo (gru1)"].map(r => `<option${r === project.region ? " selected" : ""}>${r}</option>`).join("");
  return shell("Settings", "Acme Cloud", cloudSide, `<div class="crumb">web · Settings</div><h1>Project settings</h1><p class="sub">Changes apply to the next production deploy.</p>
  <form method="post" action="/cloud">
  <div class="card"><h2>Environment variables</h2><table><tr><th>Key</th><th>Value</th><th>Environment</th></tr>${rows}</table>
    <div class="row3" style="margin-top:14px"><input name="key" placeholder="KEY"><input name="value" placeholder="Value"><select name="env"><option>Production</option><option>Preview</option><option>All</option></select></div></div>
  <div class="card"><h2>Functions</h2><label>Region<select name="region">${regions}</select></label></div>
  <div class="bar"><button class="btn" type="submit">Save</button></div></form>`, "#111827");
}
function verifyPage() {
  return shell("Confirm", "Acme Cloud", cloudSide, `<div class="crumb">web · Settings</div><h1>Confirm it's you</h1><p class="sub">Production settings need a code from your authenticator app.</p>
  <form class="card" method="post" action="/cloud/verify" style="max-width:420px">
    <label>6-digit code<input name="code" autocomplete="one-time-code" inputmode="numeric" maxlength="6" placeholder="000000"></label>
    <div class="bar" style="justify-content:flex-start"><button class="btn" type="submit">Confirm</button></div></form>`, "#111827");
}
export async function cloudRoute(req: Request, u: URL) {
  if (u.pathname === "/cloud/verify") {
    if (req.method === "POST" && project.pending) { project.region = project.pending.region; project.vars.push(...project.pending.vars); project.pending = null; return new Response(null, { status: 303, headers: { location: "/cloud" } }); }
    return verifyPage();
  }
  if (req.method === "POST") {
    const f = await req.formData();
    const key = String(f.get("key") ?? "").trim();
    project.pending = { region: String(f.get("region") ?? project.region), vars: key ? [[key, String(f.get("value") ?? ""), String(f.get("env") ?? "Production")]] : [] };
    return new Response(null, { status: 303, headers: { location: "/cloud/verify" } });
  }
  return cloudPage();
}

// Acme Notes: the page the user works in while the agents run.
export function notesPage() {
  return new Response(`<!doctype html><html><head><meta charset="utf-8"><title>Launch plan · Acme Notes</title><link rel="icon" href="data:image/svg+xml,%3Csvg%20xmlns%3D%22http%3A//www.w3.org/2000/svg%22%20viewBox%3D%220%200%2032%2032%22%3E%3Crect%20width%3D%2232%22%20height%3D%2232%22%20rx%3D%228%22%20fill%3D%22%23f5b83d%22/%3E%3Cpath%20d%3D%22M10%2011h12M10%2016h12M10%2021h7%22%20stroke%3D%22%233b2a05%22%20stroke-width%3D%222.6%22%20stroke-linecap%3D%22round%22/%3E%3C/svg%3E">
<style>body{margin:0;font:16px/1.65 -apple-system,system-ui,sans-serif;color:#1f2328;background:#fff}
.top{display:flex;justify-content:space-between;padding:12px 28px;color:#8a8f98;font-size:13px;border-bottom:1px solid #eee}
main{max-width:620px;margin:40px auto;padding:0 28px}h1{font-size:32px;letter-spacing:-.02em;margin:0 0 6px}
.meta{color:#8a8f98;font-size:13px;margin-bottom:28px}h2{font-size:18px;margin:28px 0 8px}li{margin:4px 0}
.check{list-style:none;padding:0}.check li::before{content:"";display:inline-block;width:14px;height:14px;border:1.5px solid #c7cbd1;border-radius:4px;margin-right:10px;vertical-align:-2px}
.check li.done::before{background:#f5b83d;border-color:#f5b83d}.check li.done{color:#8a8f98;text-decoration:line-through}
.caret{display:inline-block;width:2px;height:20px;background:#1f2328;vertical-align:-4px;margin-left:1px}</style></head><body>
<div class="top"><span>Acme Notes / Product</span><span>Edited just now</span></div>
<main><h1>Launch plan for 2.4</h1><div class="meta">Release on January 12</div>
<h2>Before the release</h2><ul class="check">
<li class="done">Freeze the build and tag 2.4.0</li><li>Store listing: What's new, keywords, support link</li>
<li>Production settings: CHECKOUT_V2 on, functions in Frankfurt</li><li>Test the signup flow end to end</li></ul>
<h2>Message</h2><p>Notes now work offline. Shared boards show who changed a note, and search finds text inside PDFs. We want people to try offline mode first, so the release email leads with it<span class="caret"></span></p>
</main></body></html>`, { headers: { "content-type": "text/html; charset=utf-8" } });
}

// Acme Store: a return request, then a sign-in step with a password field.
const STORE_ICON = "data:image/svg+xml," + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" rx="8" fill="#0f9d6b"/><path d="M9 12h14l-1.5 11h-11zM12.5 12a3.5 3.5 0 0 1 7 0" stroke="#fff" stroke-width="2.4" fill="none" stroke-linejoin="round"/></svg>');
const storePage = (title: string, body: string) => new Response(`<!doctype html><html><head><meta charset="utf-8"><title>${title} · Acme Store</title><link rel="icon" href="${STORE_ICON}">
<style>body{margin:0;font:15px/1.5 -apple-system,system-ui,sans-serif;color:#17201b;background:#f6f8f7}header{background:#fff;border-bottom:1px solid #e3e8e5;padding:14px 32px;font-weight:700;display:flex;gap:10px;align-items:center}
header i{width:22px;height:22px;border-radius:6px;background:#0f9d6b}main{max-width:560px;margin:36px auto;padding:0 24px}h1{font-size:24px;margin:0 0 6px}p.sub{color:#66736c;margin:0 0 22px}
form{background:#fff;border:1px solid #e3e8e5;border-radius:12px;padding:22px;display:grid;gap:14px}label{display:grid;gap:6px;font-weight:600;font-size:13px}
input,select,textarea{font:inherit;font-weight:400;padding:9px 11px;border:1px solid #cfd8d3;border-radius:8px}textarea{min-height:80px}
.btn{background:#0f9d6b;color:#fff;border:0;border-radius:8px;padding:10px 16px;font:inherit;font-weight:600}</style></head>
<body><header><i></i>Acme Store</header><main>${body}</main></body></html>`, { headers: { "content-type": "text/html; charset=utf-8" } });
export function storeRoute(u: URL) {
  if (u.pathname === "/store/signin") return storePage("Sign in", `<h1>Sign in to finish your return</h1><p class="sub">Order ${u.searchParams.get("order") || ""}</p>
  <form method="get" action="/store/done"><label>Email<input name="email" type="email" value="${u.searchParams.get("email") || ""}"></label>
  <label>Password<input name="pw" type="password" autocomplete="current-password"></label><div><button class="btn">Sign in</button></div></form>`);
  return storePage("Return an item", `<h1>Return an item</h1><p class="sub">Free returns within 30 days.</p>
  <form method="get" action="/store/signin"><label>Order number<input name="order" placeholder="A-000000"></label>
  <label>Item<select name="item"><option>Wireless headphones</option><option>Desk lamp</option><option>Travel mug</option></select></label>
  <label>Reason<textarea name="reason"></textarea></label><label>Email<input name="email" type="email"></label><div><button class="btn">Continue</button></div></form>`);
}
