// Acme: a small sample product for the dia-bridge demo. An ideas board with a form, and a signup flow
import { consoleRoute, cloudRoute, notesPage, storeRoute } from "./apps.ts";
// with one real bug (step 2 shows "$NaN / month" and "undefined seats"). Run: bun server.ts
type Idea = { id: number; title: string; category: string; votes: number; source: string; quote: string; at: number };
const ideas: Idea[] = [
  { id: 1, title: "Dark mode for the editor", category: "Editor", votes: 12, source: "", quote: "", at: Date.now() - 864e5 * 3 },
  { id: 2, title: "Export a board to CSV", category: "Other", votes: 7, source: "", quote: "", at: Date.now() - 864e5 * 6 },
];
let fresh = 0;

const esc = (s: string) => s.replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]!));
const page = (title: string, body: string, nav = "") => new Response(`<!doctype html><html><head><meta charset="utf-8">
<title>${title} · Acme</title><link rel="icon" href="data:image/svg+xml,%3Csvg%20xmlns%3D%22http%3A//www.w3.org/2000/svg%22%20viewBox%3D%220%200%2032%2032%22%3E%3Crect%20width%3D%2232%22%20height%3D%2232%22%20rx%3D%228%22%20fill%3D%22%234b5bdc%22/%3E%3Cpath%20d%3D%22M10%2022l6-13%206%2013M12.5%2017h7%22%20stroke%3D%22%23fff%22%20stroke-width%3D%223%22%20fill%3D%22none%22%20stroke-linecap%3D%22round%22%20stroke-linejoin%3D%22round%22/%3E%3C/svg%3E"><meta name="viewport" content="width=device-width">
<style>
:root{--ink:#1b1d22;--mute:#6b7080;--line:#e6e7eb;--bg:#f7f7f8;--acc:#4b5bdc}
*{box-sizing:border-box}body{margin:0;font:15px/1.5 -apple-system,system-ui,sans-serif;color:var(--ink);background:var(--bg)}
header{display:flex;align-items:center;gap:28px;padding:14px 32px;background:#fff;border-bottom:1px solid var(--line)}
.logo{font-weight:700;letter-spacing:-.02em;font-size:18px;display:flex;gap:8px;align-items:center}
.logo i{width:20px;height:20px;border-radius:6px;background:var(--acc);display:inline-block}
header a{color:var(--mute);text-decoration:none}header a.on{color:var(--ink);font-weight:600}
main{max-width:760px;margin:36px auto;padding:0 24px}h1{font-size:26px;letter-spacing:-.02em;margin:0 0 6px}
p.sub{color:var(--mute);margin:0 0 24px}
.card{background:#fff;border:1px solid var(--line);border-radius:12px}
.row{display:grid;grid-template-columns:56px 1fr auto;gap:16px;padding:16px 20px;border-top:1px solid var(--line);align-items:start}
.row:first-child{border-top:0}.votes{text-align:center;font-weight:700;font-size:18px}.votes small{display:block;font-weight:400;color:var(--mute);font-size:11px}
.row q{display:block;color:var(--mute);font-size:13px;margin-top:4px}.tag{font-size:12px;padding:2px 8px;border-radius:99px;background:#eef0fd;color:var(--acc)}
.row.new{background:#f3f5ff}.src{font-size:12px;color:var(--mute)}
.btn{display:inline-block;background:var(--acc);color:#fff;border:0;border-radius:8px;padding:9px 16px;font:inherit;font-weight:600;cursor:pointer;text-decoration:none}
.top{display:flex;justify-content:space-between;align-items:end;margin-bottom:20px}
form.card{padding:24px;display:grid;gap:16px}label{display:grid;gap:6px;font-weight:600;font-size:13px}
input,select,textarea{font:inherit;font-weight:400;padding:9px 11px;border:1px solid var(--line);border-radius:8px;background:#fff}
textarea{min-height:90px}.steps{display:flex;gap:8px;margin-bottom:18px;color:var(--mute);font-size:13px}.steps b{color:var(--ink)}
.plan{display:grid;grid-template-columns:1fr 1fr;gap:12px}.plan div{border:1px solid var(--line);border-radius:10px;padding:14px}
.price{font-size:22px;font-weight:700}
</style></head><body><header><span class="logo"><i></i>Acme</span>${nav}</header><main>${body}</main></body></html>`,
  { headers: { "content-type": "text/html; charset=utf-8" } });
const nav = (on: string) => ["Ideas:/ideas", "Docs:#", "Pricing:#"].map(x => { const [n, h] = x.split(":"); return `<a href="${h}" class="${n === on ? "on" : ""}">${n}</a>`; }).join("");

function board() {
  const rows = [...ideas].sort((a, b) => b.at - a.at).map(i => `<div class="row ${i.id > 2 && Date.now() - i.at < 6e4 ? "new" : ""}">
    <div class="votes">${i.votes}<small>votes</small></div>
    <div><b>${esc(i.title)}</b>${i.quote ? `<q>${esc(i.quote)}</q>` : ""}${i.source ? `<div class="src">${esc(i.source.replace(/^https?:\/\/(www\.)?/, "").slice(0, 60))}</div>` : ""}</div>
    <span class="tag">${esc(i.category)}</span></div>`).join("");
  return page("Ideas", `<div class="top"><div><h1>Ideas</h1><p class="sub" style="margin:0">What people ask us to build next.</p></div>
    <a class="btn" href="/ideas/new">New idea</a></div><div class="card">${rows}</div>`, nav("Ideas"));
}

function newIdea() {
  return page("New idea", `<h1>New idea</h1><p class="sub">Add a request to the board.</p>
  <form class="card" method="post" action="/ideas">
    <label>Title<input name="title" required placeholder="What should we build?"></label>
    <label>Category<select name="category"><option>Editor</option><option>Sync</option><option>Search</option><option>Mobile</option><option>Other</option></select></label>
    <label>Votes on the source<input name="votes" type="number" min="0" value="0"></label>
    <label>Source link<input name="source" type="url" placeholder="https://"></label>
    <label>Quote<textarea name="quote" placeholder="What the person said"></textarea></label>
    <div><button class="btn" type="submit">Add to board</button></div>
  </form>`, nav("Ideas"));
}

const signupNav = "";
function step1() {
  return page("Sign up", `<div class="steps"><b>1 Account</b>· 2 Plan · 3 Review</div><h1>Create your Acme account</h1><p class="sub">Free for 14 days.</p>
  <form class="card" method="get" action="/signup/plan">
    <label>Full name<input name="name" required></label>
    <label>Work email<input name="email" type="email" required></label>
    <label>Company<input name="company"></label>
    <label>Team size<select name="team"><option value="1-5">1 to 5</option><option value="6-20">6 to 20</option><option value="21-100">21 to 100</option></select></label>
    <div><button class="btn" type="submit">Continue</button></div></form>`, signupNav);
}
function step2(q: URLSearchParams) {
  // The bug: the plan page reads "size", but step 1 sends "team".
  const seats = q.get("size") ?? undefined;
  const price = 12 * Number(String(seats).split("-")[1]);
  return page("Choose a plan", `<div class="steps">1 Account · <b>2 Plan</b> · 3 Review</div><h1>Choose a plan</h1>
  <h2 style="font-size:17px;margin:0 0 18px;font-weight:600">${esc(q.get("company") || q.get("name") || "Your team")}: ${seats} seats</h2>
  <form class="card" method="get" action="/signup/review"><div class="plan">
    <div><b>Starter</b><div class="price">$0</div><small>Up to 3 boards</small></div>
    <div><b>Team</b><div class="price">$${price} / month</div><small>$12 a seat</small></div></div>
    <label>Plan<select name="plan"><option>Starter: $0</option><option>Team: $${price} / month for ${seats} seats</option></select></label>
    <div><button class="btn" type="submit">Continue</button></div></form>`, signupNav);
}
function step3(q: URLSearchParams) {
  return page("Review", `<div class="steps">1 Account · 2 Plan · <b>3 Review</b></div><h1>Review and create</h1><p class="sub">Check your details.</p>
  <form class="card" method="get" action="/signup/done">
    <div><b>Plan</b><div>${esc(q.get("plan") || "")}</div></div>
    <div><button class="btn" type="submit">Create account</button></div></form>`, signupNav);
}

Bun.serve({
  port: Number(process.env.PORT ?? 4173), hostname: "127.0.0.1",
  async fetch(req) {
    const u = new URL(req.url);
    if (u.pathname === "/" || u.pathname === "/ideas") {
      if (req.method === "POST") {
        const f = await req.formData();
        ideas.push({ id: ideas.length + 1 + fresh++, title: String(f.get("title") ?? ""), category: String(f.get("category") ?? "Other"),
          votes: Number(f.get("votes") ?? 0), source: String(f.get("source") ?? ""), quote: String(f.get("quote") ?? ""), at: Date.now() });
        return new Response(null, { status: 303, headers: { location: "/ideas" } });
      }
      return board();
    }
    if (u.pathname === "/ideas/new") return newIdea();
    if (u.pathname === "/signup") return step1();
    if (u.pathname === "/signup/plan") return step2(u.searchParams);
    if (u.pathname === "/signup/review") return step3(u.searchParams);
    // The second bug: creating the account fails.
    if (u.pathname === "/signup/done") return page("Error", `<h1>Something went wrong</h1><p class="sub">We could not create your account. Error 500: seats must be a number.</p><a class="btn" href="/signup">Start again</a>`);
    if (u.pathname === "/notes") return notesPage();
    if (u.pathname.startsWith("/store")) return storeRoute(u);
    if (u.pathname.startsWith("/console")) return consoleRoute(req, u);
    if (u.pathname.startsWith("/cloud")) return cloudRoute(req, u);
    return new Response("Not found", { status: 404 });
  },
});
console.log("acme on http://127.0.0.1:" + (process.env.PORT ?? 4173));
