// Solanum's themes marketplace, as a Cloudflare Worker: the list people browse in Solanum (Extensions › Themes), theme
// files, likes and install counts, reports, and uploads, which wait in a review queue (/admin, behind Cloudflare
// Access) and are never served until approved. The app is open source, so it holds no secret: every rule is here.
// See README.md for deploying it, and Sources/Core/ThemeService.swift for the app's side.

import { accessUser, bearer, outside, privateHash, readSession, signSession, type Session } from "./auth";
import { ADMIN_PAGE, LINK_PAGE } from "./pages";
import { listMeta, MAX_BYTES, MAX_JSON_BYTES, Problem, readThemeFile, slug } from "./theme";

export interface Env {
  DB: D1Database;
  FILES: R2Bucket;
  SESSION_SECRET: string;
  GITHUB_CLIENT_ID: string;
  ACCESS_TEAM_DOMAIN: string;
  ACCESS_AUD: string;
  UPLOADS_PER_HOUR: string;
  UPLOADS_PER_DAY: string;
  PENDING_MAX_THEMES: string;
  PENDING_MAX_BYTES: string;
  MIN_ACCOUNT_AGE_DAYS: string;
}

const DAY = 86400;
const PENDING_DAYS = 14;
const SESSION_DAYS = 90;
const REPORTS_PER_DAY = 10;
const THEME_TYPE = "application/vnd.solanum.theme";

const now = () => Math.floor(Date.now() / 1000);

function json(body: unknown, status = 200, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store", ...headers },
  });
}

function fail(message: string, status: number): Response {
  return json({ error: message }, status);
}

function num(v: string | undefined, fallback: number): number {
  const n = Number(v);
  return Number.isFinite(n) && n >= 0 ? n : fallback;
}

function clientIP(req: Request): string {
  return req.headers.get("CF-Connecting-IP") ?? "unknown";
}

interface ThemeRow {
  id: string;
  status: string;
  replaces: string | null;
  name: string;
  author: string;
  description: string;
  meta: string;
  owner_id: number;
  owner_login: string;
  bytes: number;
  likes: number;
  installs: number;
  reports: number;
  created_at: number;
  reviewed_at: number | null;
  review_note: string;
}

function listItem(r: ThemeRow, liked: boolean): Record<string, unknown> {
  const meta = JSON.parse(r.meta) as Record<string, unknown>;
  return {
    id: r.id, name: r.name, author: r.owner_login, description: r.description, ...meta,
    likes: r.likes, installs: r.installs, liked,
  };
}

async function theme(env: Env, id: string, status = "approved"): Promise<ThemeRow | null> {
  return env.DB.prepare("SELECT * FROM themes WHERE id = ? AND status = ?").bind(id, status).first<ThemeRow>();
}

async function deletePrefix(env: Env, prefix: string): Promise<void> {
  let cursor: string | undefined;
  do {
    const page = await env.FILES.list({ prefix, cursor });
    if (page.objects.length) await env.FILES.delete(page.objects.map((o) => o.key));
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);
}

async function copyPrefix(env: Env, from: string, to: string): Promise<string[]> {
  const page = await env.FILES.list({ prefix: from });
  const names: string[] = [];
  for (const o of page.objects) {
    const obj = await env.FILES.get(o.key);
    if (!obj) continue;
    const name = o.key.slice(from.length);
    await env.FILES.put(to + name, await obj.arrayBuffer(), { httpMetadata: obj.httpMetadata });
    names.push(name);
  }
  return names;
}

async function recent(env: Env, kind: string, who: string, since: number): Promise<number> {
  const r = await env.DB.prepare("SELECT COUNT(*) AS n FROM events WHERE kind = ? AND who = ? AND created_at > ?").bind(kind, who, since).first<{ n: number }>();
  return r?.n ?? 0;
}

async function banned(env: Env, uid: number): Promise<boolean> {
  return (await env.DB.prepare("SELECT 1 AS b FROM bans WHERE github_id = ?").bind(uid).first()) !== null;
}

function contentType(name: string): string {
  return name.endsWith(".png") ? "image/png" : name.endsWith(".jpg") ? "image/jpeg" : THEME_TYPE;
}

// MARK: The app's API

async function config(env: Env): Promise<Response> {
  return json({ github_client_id: env.GITHUB_CLIENT_ID ?? "", max_bytes: MAX_BYTES, pending_days: PENDING_DAYS });
}

async function startSession(req: Request, env: Env): Promise<Response> {
  if (!env.SESSION_SECRET) return fail("The themes service isn't set up yet (it has no SESSION_SECRET).", 503);
  const body = (await req.json().catch(() => null)) as { github_token?: unknown } | null;
  const token = body?.github_token;
  if (typeof token !== "string" || token.length < 10 || token.length > 400) return fail("Sign in with GitHub first.", 400);
  const user = await outside.githubUser(token);
  if (!user) return fail("GitHub didn't recognize that sign-in. Try again.", 401);
  if (await banned(env, user.id)) return fail("This GitHub account can't use the themes service.", 403);
  const born = Math.floor(Date.parse(user.created_at) / 1000) || 0;
  const session: Session = { uid: user.id, login: user.login, born, exp: now() + SESSION_DAYS * DAY };
  return json({ token: await signSession(session, env.SESSION_SECRET), login: user.login });
}

async function list(req: Request, env: Env, session: Session | null): Promise<Response> {
  const q = (new URL(req.url).searchParams.get("q") ?? "").trim().slice(0, 80);
  let sql = "SELECT * FROM themes WHERE status = 'approved'";
  const args: unknown[] = [];
  if (q) {
    const like = "%" + q.replace(/[\\%_]/g, (c) => "\\" + c) + "%";
    sql += " AND (name LIKE ?1 ESCAPE '\\' OR owner_login LIKE ?1 ESCAPE '\\' OR description LIKE ?1 ESCAPE '\\')";
    args.push(like);
  }
  sql += " ORDER BY likes DESC, installs DESC, created_at DESC LIMIT 500";
  const rows = (await env.DB.prepare(sql).bind(...args).all<ThemeRow>()).results;
  let liked = new Set<string>();
  if (session) {
    const mine = await env.DB.prepare("SELECT theme_id FROM likes WHERE user_id = ?").bind(session.uid).all<{ theme_id: string }>();
    liked = new Set(mine.results.map((r) => r.theme_id));
  }
  return json({ themes: rows.map((r) => listItem(r, liked.has(r.id))) }, 200, session ? {} : { "Cache-Control": "public, max-age=60" });
}

async function download(req: Request, env: Env, id: string, ctx: ExecutionContext): Promise<Response> {
  const row = await theme(env, id);
  const obj = row && (await env.FILES.get(`public/${id}/theme.solanumtheme`));
  if (!row || !obj) return fail("That theme isn't in the marketplace.", 404);
  // An install, once a day for each address (kept only as a hash).
  ctx.waitUntil((async () => {
    const day = Math.floor(now() / DAY);
    const who = await privateHash(env.SESSION_SECRET ?? "", "install", clientIP(req), id, String(day));
    const r = await env.DB.prepare("INSERT OR IGNORE INTO installs (theme_id, who, day) VALUES (?, ?, ?)").bind(id, who, day).run();
    if (r.meta.changes) await env.DB.prepare("UPDATE themes SET installs = installs + 1 WHERE id = ?").bind(id).run();
  })());
  const file = row.name.replace(/[^\p{L}\p{N} ._-]/gu, "-") + ".solanumtheme";
  return new Response(obj.body, {
    headers: {
      "Content-Type": THEME_TYPE,
      "Content-Disposition": `attachment; filename="theme.solanumtheme"; filename*=UTF-8''${encodeURIComponent(file)}`,
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
    },
  });
}

async function preview(env: Env, id: string): Promise<Response> {
  const row = await theme(env, id);
  const image = row ? (JSON.parse(row.meta).image as string | null) : null;
  const obj = image ? await env.FILES.get(`public/${id}/${image}`) : null;
  if (!obj || !image) return fail("No preview.", 404);
  return new Response(obj.body, {
    headers: { "Content-Type": contentType(image), "Cache-Control": "public, max-age=86400", "X-Content-Type-Options": "nosniff" },
  });
}

async function like(env: Env, id: string, session: Session, on: boolean): Promise<Response> {
  if (!(await theme(env, id))) return fail("That theme isn't in the marketplace.", 404);
  const r = on
    ? await env.DB.prepare("INSERT OR IGNORE INTO likes (theme_id, user_id) VALUES (?, ?)").bind(id, session.uid).run()
    : await env.DB.prepare("DELETE FROM likes WHERE theme_id = ? AND user_id = ?").bind(id, session.uid).run();
  if (r.meta.changes) await env.DB.prepare(`UPDATE themes SET likes = MAX(0, likes ${on ? "+" : "-"} 1) WHERE id = ?`).bind(id).run();
  const row = await theme(env, id);
  return json({ likes: row?.likes ?? 0, liked: on });
}

async function report(req: Request, env: Env, id: string, session: Session | null): Promise<Response> {
  if (!(await theme(env, id))) return fail("That theme isn't in the marketplace.", 404);
  const body = (await req.json().catch(() => null)) as { reason?: unknown } | null;
  const reason = typeof body?.reason === "string" ? body.reason.trim().slice(0, 500) : "";
  const who = session ? `u:${session.uid}` : `ip:${await privateHash(env.SESSION_SECRET ?? "", "report", clientIP(req))}`;
  if ((await recent(env, "report", who, now() - DAY)) >= REPORTS_PER_DAY) return fail("That's a lot of reports for one day. Try again tomorrow.", 429);
  await env.DB.prepare("INSERT INTO events (kind, who, created_at) VALUES ('report', ?, ?)").bind(who, now()).run();
  const r = await env.DB.prepare("INSERT OR IGNORE INTO reports (theme_id, who, reason, created_at) VALUES (?, ?, ?, ?)").bind(id, who, reason, now()).run();
  if (r.meta.changes) await env.DB.prepare("UPDATE themes SET reports = reports + 1 WHERE id = ?").bind(id).run();
  return json({ ok: true, message: "Thanks. Someone will look at it." });
}

async function upload(req: Request, env: Env, session: Session): Promise<Response> {
  if (await banned(env, session.uid)) return fail("This GitHub account can't share themes.", 403);
  const minAge = num(env.MIN_ACCOUNT_AGE_DAYS, 7);
  if (session.born > now() - minAge * DAY) return fail(`GitHub accounts newer than ${minAge} days can't share themes yet.`, 403);
  const limit = MAX_BYTES + MAX_JSON_BYTES + 4096;
  if (Number(req.headers.get("Content-Length") ?? 0) > limit) return fail("That theme file is bigger than 5 MB.", 413);
  const ip = `ip:${await privateHash(env.SESSION_SECRET, "upload", clientIP(req))}`, user = `u:${session.uid}`;
  const perHour = num(env.UPLOADS_PER_HOUR, 5), perDay = num(env.UPLOADS_PER_DAY, 20);
  for (const who of [user, ip]) {
    if ((await recent(env, "upload", who, now() - 3600)) >= perHour) return fail(`That's ${perHour} themes in an hour, the most for now. Try again later.`, 429);
    if ((await recent(env, "upload", who, now() - DAY)) >= perDay) return fail(`That's ${perDay} themes today, the most for a day. Try again tomorrow.`, 429);
  }
  const bytes = new Uint8Array(await req.arrayBuffer());
  if (bytes.length > limit) return fail("That theme file is bigger than 5 MB.", 413);
  const queue = await env.DB.prepare("SELECT COUNT(*) AS n, COALESCE(SUM(bytes), 0) AS b FROM themes WHERE status = 'pending'").first<{ n: number; b: number }>();
  if ((queue?.n ?? 0) >= num(env.PENDING_MAX_THEMES, 300) || (queue?.b ?? 0) + bytes.length > num(env.PENDING_MAX_BYTES, 500 * 1024 * 1024)) {
    return fail("The review queue is full right now. Try again in a few days.", 503);
  }
  // Counted before it's read, so a stream of broken files is limited too.
  for (const who of [user, ip]) await env.DB.prepare("INSERT INTO events (kind, who, created_at) VALUES ('upload', ?, ?)").bind(who, now()).run();
  let file;
  try {
    file = await readThemeFile(bytes);
  } catch (e) {
    if (e instanceof Problem) return fail(e.message, 422);
    throw e;
  }
  const name = file.json.name as string;
  // Sent again before it was reviewed: the new one takes its place. A theme of theirs already approved is updated
  // once this is approved.
  const earlier = await env.DB.prepare("SELECT id FROM themes WHERE owner_id = ? AND lower(name) = lower(?) AND status = 'pending'").bind(session.uid, name).all<{ id: string }>();
  for (const e of earlier.results) {
    await deletePrefix(env, `pending/${e.id}/`);
    await env.DB.prepare("DELETE FROM themes WHERE id = ?").bind(e.id).run();
  }
  const approved = await env.DB.prepare("SELECT id FROM themes WHERE owner_id = ? AND lower(name) = lower(?) AND status = 'approved'").bind(session.uid, name).first<{ id: string }>();
  const base = slug(name);
  let id = base;
  for (let n = 2; await env.DB.prepare("SELECT 1 AS x FROM themes WHERE id = ?").bind(id).first(); n++) {
    if (n > 500) return fail("Too many themes have that name. Try another.", 409);
    id = `${base}-${n}`;
  }
  await env.FILES.put(`pending/${id}/theme.solanumtheme`, bytes, { httpMetadata: { contentType: THEME_TYPE } });
  for (const p of file.pictures) await env.FILES.put(`pending/${id}/${p.name}`, p.data, { httpMetadata: { contentType: contentType(p.name) } });
  await env.DB.prepare(
    "INSERT INTO themes (id, status, replaces, name, author, description, meta, owner_id, owner_login, bytes, created_at) VALUES (?, 'pending', ?, ?, ?, ?, ?, ?, ?, ?, ?)",
  ).bind(id, approved?.id ?? null, name, (file.json.author as string | undefined) ?? "", (file.json.description as string | undefined) ?? "",
    JSON.stringify(listMeta(file)), session.uid, session.login, bytes.length, now()).run();
  return json({
    id, status: "pending",
    message: approved ? "Sent for review. Once it's approved, it replaces your theme in the marketplace."
      : "Sent for review. It appears in the marketplace once it's approved.",
  }, 202);
}

// MARK: Review (/admin, behind Cloudflare Access)

async function review(env: Env, id: string, action: string, note: string): Promise<Response> {
  const row = await env.DB.prepare("SELECT * FROM themes WHERE id = ?").bind(id).first<ThemeRow>();
  if (!row) return fail("No such theme.", 404);
  if (action === "approve") {
    if (row.status !== "pending") return fail("Only a theme waiting for review can be approved.", 409);
    const target = row.replaces && (await theme(env, row.replaces)) ? row.replaces : id;
    if (target !== id) await deletePrefix(env, `public/${target}/`);
    await copyPrefix(env, `pending/${id}/`, `public/${target}/`);
    await deletePrefix(env, `pending/${id}/`);
    if (target !== id) {
      await env.DB.prepare("UPDATE themes SET name = ?, author = ?, description = ?, meta = ?, bytes = ?, reviewed_at = ?, review_note = ? WHERE id = ?")
        .bind(row.name, row.author, row.description, row.meta, row.bytes, now(), note, target).run();
      await env.DB.prepare("DELETE FROM themes WHERE id = ?").bind(id).run();
    } else {
      await env.DB.prepare("UPDATE themes SET status = 'approved', reviewed_at = ?, review_note = ? WHERE id = ?").bind(now(), note, id).run();
    }
    return json({ ok: true, id: target });
  }
  if (action === "reject") {
    if (row.status !== "pending") return fail("Only a theme waiting for review can be rejected.", 409);
    await deletePrefix(env, `pending/${id}/`);
    await env.DB.prepare("UPDATE themes SET status = 'rejected', reviewed_at = ?, review_note = ? WHERE id = ?").bind(now(), note, id).run();
    return json({ ok: true });
  }
  if (action === "takedown") {
    if (row.status !== "approved") return fail("Only a theme in the marketplace can be taken down.", 409);
    await deletePrefix(env, `public/${id}/`);
    await env.DB.prepare("UPDATE themes SET status = 'removed', reviewed_at = ?, review_note = ? WHERE id = ?").bind(now(), note, id).run();
    return json({ ok: true });
  }
  if (action === "dismiss") {
    await env.DB.prepare("DELETE FROM reports WHERE theme_id = ?").bind(id).run();
    await env.DB.prepare("UPDATE themes SET reports = 0 WHERE id = ?").bind(id).run();
    return json({ ok: true });
  }
  return fail("No such action.", 400);
}

async function ban(env: Env, body: { github_id?: unknown; login?: unknown; reason?: unknown; takedown?: unknown }): Promise<Response> {
  const uid = Number(body.github_id);
  if (!Number.isInteger(uid) || uid <= 0) return fail("Which account?", 400);
  const login = typeof body.login === "string" ? body.login.slice(0, 60) : "";
  await env.DB.prepare("INSERT OR REPLACE INTO bans (github_id, login, reason, created_at) VALUES (?, ?, ?, ?)")
    .bind(uid, login, typeof body.reason === "string" ? body.reason.slice(0, 300) : "", now()).run();
  // Whatever they have waiting goes; what's in the marketplace too, if asked.
  const theirs = await env.DB.prepare("SELECT id, status FROM themes WHERE owner_id = ? AND status IN ('pending', 'approved')").bind(uid).all<{ id: string; status: string }>();
  for (const t of theirs.results) {
    if (t.status === "pending") await review(env, t.id, "reject", "banned");
    else if (body.takedown === true) await review(env, t.id, "takedown", "banned");
  }
  return json({ ok: true });
}

async function queue(env: Env): Promise<Response> {
  const pending = await env.DB.prepare("SELECT * FROM themes WHERE status = 'pending' ORDER BY created_at").all<ThemeRow>();
  const reported = await env.DB.prepare("SELECT * FROM themes WHERE status = 'approved' AND reports > 0 ORDER BY reports DESC LIMIT 100").all<ThemeRow>();
  const reasons = await env.DB.prepare("SELECT theme_id, reason, created_at FROM reports ORDER BY created_at DESC LIMIT 500").all<{ theme_id: string; reason: string; created_at: number }>();
  const bans = await env.DB.prepare("SELECT * FROM bans ORDER BY created_at DESC").all();
  const totals = await env.DB.prepare("SELECT COUNT(*) AS n, COALESCE(SUM(bytes), 0) AS b FROM themes WHERE status = 'pending'").first<{ n: number; b: number }>();
  const show = (r: ThemeRow) => ({ ...r, meta: JSON.parse(r.meta), reasons: reasons.results.filter((x) => x.theme_id === r.id).map((x) => x.reason) });
  return json({
    pending: pending.results.map(show), reported: reported.results.map(show), bans: bans.results,
    totals: { themes: totals?.n ?? 0, bytes: totals?.b ?? 0, max_themes: num(env.PENDING_MAX_THEMES, 300), max_bytes: num(env.PENDING_MAX_BYTES, 0) },
  });
}

async function admin(req: Request, env: Env, path: string): Promise<Response> {
  const who = await accessUser(req, env.ACCESS_TEAM_DOMAIN, env.ACCESS_AUD);
  if (!who) return fail("This page is for the marketplace's reviewers (through Cloudflare Access).", 403);
  if (path === "/admin" || path === "/admin/") {
    return new Response(ADMIN_PAGE, {
      headers: {
        "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store",
        "Content-Security-Policy": "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src 'self'; connect-src 'self'; frame-ancestors 'none'",
      },
    });
  }
  const file = path.match(/^\/admin\/file\/(pending|public)\/([a-z0-9-]+)\/((?:background|icon)\.(?:png|jpg))$/);
  if (req.method === "GET" && file) {
    const obj = await env.FILES.get(`${file[1]}/${file[2]}/${file[3]}`);
    return obj ? new Response(obj.body, { headers: { "Content-Type": contentType(file[3]), "X-Content-Type-Options": "nosniff" } }) : fail("No such file.", 404);
  }
  if (req.method === "GET" && path === "/admin/api/queue") return queue(env);
  // Changes only from the page itself: a header a cross-site form can't send.
  if (req.headers.get("X-Solanum-Admin") !== "1") return fail("Use the review page.", 403);
  const act = path.match(/^\/admin\/api\/themes\/([a-z0-9-]+)\/(approve|reject|takedown|dismiss)$/);
  if (req.method === "POST" && act) {
    const body = (await req.json().catch(() => ({}))) as { note?: unknown };
    return review(env, act[1], act[2], typeof body.note === "string" ? body.note.slice(0, 300) : "");
  }
  if (req.method === "POST" && path === "/admin/api/bans") return ban(env, (await req.json().catch(() => ({}))) as Record<string, unknown>);
  const unban = path.match(/^\/admin\/api\/bans\/(\d+)$/);
  if (req.method === "DELETE" && unban) {
    await env.DB.prepare("DELETE FROM bans WHERE github_id = ?").bind(Number(unban[1])).run();
    return json({ ok: true });
  }
  return fail("Not found.", 404);
}

// MARK: Housekeeping

export async function tidy(env: Env, at = now()): Promise<void> {
  // Uploads nobody reviewed in time go (the bucket's lifecycle rule removes their files too; this keeps the list right).
  const old = await env.DB.prepare("SELECT id FROM themes WHERE status = 'pending' AND created_at < ?").bind(at - PENDING_DAYS * DAY).all<{ id: string }>();
  for (const t of old.results) {
    await deletePrefix(env, `pending/${t.id}/`);
    await env.DB.prepare("UPDATE themes SET status = 'expired' WHERE id = ?").bind(t.id).run();
  }
  await env.DB.prepare("DELETE FROM events WHERE created_at < ?").bind(at - 2 * DAY).run();
  await env.DB.prepare("DELETE FROM installs WHERE day < ?").bind(Math.floor(at / DAY) - 1).run();
}

async function route(req: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
  const url = new URL(req.url);
  const path = url.pathname;
  if (path === "/admin" || path.startsWith("/admin/")) return admin(req, env, path);
  if (req.method === "GET" && (path === "/t" || path === "/t/")) {
    return new Response(LINK_PAGE, {
      headers: {
        "Content-Type": "text/html; charset=utf-8", "Cache-Control": "public, max-age=3600",
        "Content-Security-Policy": "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-ancestors 'none'",
      },
    });
  }
  if (req.method === "GET" && path === "/") {
    return new Response("Solanum's themes marketplace. Browse it in Solanum: Extensions › Themes.\n", { headers: { "Content-Type": "text/plain; charset=utf-8" } });
  }
  if (req.method === "GET" && path === "/api/config") return config(env);
  if (req.method === "POST" && path === "/api/session") return startSession(req, env);
  const session = await readSession(bearer(req), env.SESSION_SECRET);
  if (req.method === "GET" && path === "/api/themes") return list(req, env, session);
  if (req.method === "POST" && path === "/api/themes") return session ? upload(req, env, session) : fail("Sign in with GitHub to share a theme.", 401);
  const m = path.match(/^\/api\/themes\/([a-z0-9-]{1,60})\/(file|preview|like|report)$/);
  if (m) {
    const [, id, what] = m;
    if (req.method === "GET" && what === "file") return download(req, env, id, ctx);
    if (req.method === "GET" && what === "preview") return preview(env, id);
    if ((req.method === "POST" || req.method === "DELETE") && what === "like") {
      return session ? like(env, id, session, req.method === "POST") : fail("Sign in with GitHub to like a theme.", 401);
    }
    if (req.method === "POST" && what === "report") return report(req, env, id, session);
  }
  return fail("Not found.", 404);
}

export default {
  async fetch(req: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    try {
      return await route(req, env, ctx);
    } catch (e) {
      console.error(e);
      return fail("Something went wrong on the themes service.", 500);
    }
  },
  async scheduled(_c: ScheduledController, env: Env, ctx: ExecutionContext): Promise<void> {
    ctx.waitUntil(tidy(env));
  },
} satisfies ExportedHandler<Env>;
