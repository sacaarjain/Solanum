// The service's two web pages: /t, which hands a theme link to Solanum (for places that only make web links
// clickable), and /admin, the review queue. Both build everything with textContent, never markup from data.

const STYLE = `
  :root { color-scheme: dark; --bg: #111312; --card: #1b1e1c; --fg: #d7d3c7; --dim: #8d8a80; --accent: #a584e8; --red: #e3573f; --green: #8ba47b; }
  * { box-sizing: border-box; }
  body { margin: 0; background: var(--bg); color: var(--fg); font: 14px/1.45 -apple-system, "Segoe UI", system-ui, sans-serif; }
  main { max-width: 1100px; margin: 0 auto; padding: 32px 24px; }
  h1 { font-size: 22px; margin: 0 0 4px; } h2 { font-size: 15px; margin: 28px 0 10px; text-transform: uppercase; letter-spacing: .06em; color: var(--dim); }
  .dim { color: var(--dim); } .err { color: var(--red); }
  button, a.button { font: 600 12px system-ui, sans-serif; border: 1px solid #ffffff22; background: #ffffff12; color: var(--fg); border-radius: 7px; padding: 6px 12px; cursor: pointer; text-decoration: none; display: inline-block; }
  button.primary, a.button.primary { background: var(--accent); color: #fff; border-color: transparent; }
  button.danger { color: var(--red); background: #e3573f22; }
  .grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(320px, 1fr)); gap: 16px; }
  .card { background: var(--card); border: 1px solid #ffffff18; border-radius: 10px; padding: 12px; }
  .preview { height: 120px; border-radius: 6px; position: relative; overflow: hidden; background-size: cover; background-position: center; font: 11px ui-monospace, Menlo, monospace; padding: 10px; }
  .swatches { position: absolute; left: 10px; right: 10px; bottom: 10px; display: flex; gap: 2px; } .swatches i { flex: 1; height: 8px; border-radius: 2px; }
  .row { display: flex; gap: 8px; flex-wrap: wrap; margin-top: 10px; align-items: center; }
  input { font: inherit; background: #00000033; border: 1px solid #ffffff22; color: var(--fg); border-radius: 6px; padding: 5px 8px; flex: 1; min-width: 120px; }
`;

export const LINK_PAGE = `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>A Solanum theme</title><style>${STYLE} main { max-width: 560px; padding-top: 80px; text-align: center; }</style></head>
<body><main>
<h1>A theme for Solanum</h1>
<p class="dim" id="what">Opening it in Solanum…</p>
<p><a class="button primary" id="open" href="#">Open in Solanum</a></p>
<p class="dim">No Solanum yet? It's a terminal for the Mac and Windows. Once it's installed, come back to this page, or copy the link
below and choose <b>Install Theme from Link…</b> in its command palette.</p>
<p><input id="link" readonly></p>
</main>
<script>
  const payload = location.hash.slice(1);
  const ok = /^[A-Za-z0-9_-]{8,12000}$/.test(payload);
  const link = ok ? "solanum://theme/" + payload : "";
  document.getElementById("link").value = link;
  if (ok) {
    document.getElementById("open").href = link;
    location.href = link;
  } else {
    document.getElementById("what").textContent = "This link is cut short. Ask for it again.";
    document.getElementById("open").remove();
  }
</script>
</body></html>`;

export const ADMIN_PAGE = `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Solanum themes: review</title><style>${STYLE}</style></head>
<body><main>
<h1>Themes waiting for review</h1>
<p class="dim" id="totals">Loading…</p>
<div class="grid" id="pending"></div>
<h2>Reported</h2><div class="grid" id="reported"></div>
<h2>Banned accounts</h2><div id="bans"></div>
</main>
<script>
const el = (tag, attrs = {}, ...kids) => {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) k === "text" ? (e.textContent = v) : k.startsWith("on") ? (e[k] = v) : e.setAttribute(k, v);
  for (const k of kids) e.append(k);
  return e;
};
async function call(method, path, body) {
  const r = await fetch(path, { method, headers: { "Content-Type": "application/json", "X-Solanum-Admin": "1" }, body: body ? JSON.stringify(body) : undefined });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) alert(j.error || ("Failed (" + r.status + ")"));
  load();
}
function preview(t, where) {
  const m = t.meta, p = el("div", { class: "preview" });
  p.style.background = "linear-gradient(" + m.background + ", " + (m.background2 || m.background) + ")";
  if (m.image) { p.style.backgroundImage = "linear-gradient(#0006, #0006), url(/admin/file/" + where + "/" + encodeURIComponent(t.id) + "/" + encodeURIComponent(m.image) + ")"; }
  const line = (s, c) => { const d = el("div", { text: s }); d.style.color = c; return d; };
  p.append(line("~/projects main", m.ansi[4]), line("$ git status", m.foreground), line("modified: theme.json", m.ansi[1]), line("new file: background.jpg", m.ansi[2]));
  const sw = el("div", { class: "swatches" });
  for (const c of m.ansi) { const i = el("i"); i.style.background = c; sw.append(i); }
  p.append(sw);
  return p;
}
function card(t, where, actions) {
  const note = el("input", { placeholder: "Note (optional)" });
  const c = el("div", { class: "card" }, preview(t, where),
    el("div", { text: t.name }), el("div", { class: "dim", text: "by @" + t.owner_login + " · " + Math.round(t.bytes / 1024) + " KB · " + new Date(t.created_at * 1000).toLocaleString() }));
  if (t.replaces) c.append(el("div", { class: "dim", text: "Updates " + t.replaces }));
  if (t.description) c.append(el("div", { text: t.description }));
  for (const r of t.reasons || []) c.append(el("div", { class: "err", text: "Reported: " + (r || "(no reason)") }));
  const row = el("div", { class: "row" }, note);
  for (const [label, cls, fn] of actions) row.append(el("button", { class: cls, text: label, onclick: () => fn(note.value) }));
  row.append(el("button", { class: "danger", text: "Ban @" + t.owner_login, onclick: () => {
    if (!confirm("Ban @" + t.owner_login + "? Their themes waiting for review are rejected, and they can't upload again.")) return;
    call("POST", "/admin/api/bans", { github_id: t.owner_id, login: t.owner_login, reason: note.value, takedown: confirm("Also take down their themes already in the marketplace?") });
  } }));
  c.append(row);
  return c;
}
async function load() {
  const r = await fetch("/admin/api/queue");
  if (!r.ok) { document.getElementById("totals").textContent = "Couldn't load the queue (" + r.status + ")."; return; }
  const q = await r.json();
  document.getElementById("totals").textContent = q.totals.themes + " waiting (" + (q.totals.bytes / 1048576).toFixed(1) + " MB) of at most " + q.totals.max_themes +
    " (" + (q.totals.max_bytes / 1048576).toFixed(0) + " MB). Uploads not reviewed in 14 days are removed.";
  const pending = document.getElementById("pending"), reported = document.getElementById("reported"), bans = document.getElementById("bans");
  pending.replaceChildren(...q.pending.map((t) => card(t, "pending", [
    ["Approve", "primary", (n) => call("POST", "/admin/api/themes/" + t.id + "/approve", { note: n })],
    ["Reject", "", (n) => call("POST", "/admin/api/themes/" + t.id + "/reject", { note: n })],
  ])));
  if (!q.pending.length) pending.append(el("p", { class: "dim", text: "Nothing to review." }));
  reported.replaceChildren(...q.reported.map((t) => card(t, "public", [
    ["Take Down", "danger", (n) => call("POST", "/admin/api/themes/" + t.id + "/takedown", { note: n })],
    ["Dismiss Reports", "", () => call("POST", "/admin/api/themes/" + t.id + "/dismiss", {})],
  ])));
  if (!q.reported.length) reported.append(el("p", { class: "dim", text: "No reports." }));
  bans.replaceChildren(...q.bans.map((b) => el("div", { class: "row" }, el("span", { text: "@" + b.login + " (" + b.github_id + ")" + (b.reason ? ": " + b.reason : "") }),
    el("button", { text: "Unban", onclick: () => call("DELETE", "/admin/api/bans/" + b.github_id) }))));
  if (!q.bans.length) bans.append(el("p", { class: "dim", text: "None." }));
}
load();
</script>
</body></html>`;
