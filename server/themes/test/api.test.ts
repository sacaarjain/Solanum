import { env } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { tidy } from "../src/index";
import { accessJWT, admin, call, person, png, publish, sessionFor, themeFile, themeJSON, zip } from "./helpers";

type Listed = { id: string; name: string; author: string; likes: number; installs: number; liked: boolean; image: string | null; files: string[] };

async function listed(session?: string, q = ""): Promise<Listed[]> {
  const r = await call("/api/themes" + (q ? "?q=" + encodeURIComponent(q) : ""), { session });
  return ((await r.json()) as { themes: Listed[] }).themes;
}

describe("signing in", () => {
  it("hands out the GitHub client id", async () => {
    expect(await (await call("/api/config")).json()).toMatchObject({ github_client_id: "Iv1.testclient" });
  });

  it("trades a GitHub token for a session, and refuses unknown tokens and banned accounts", async () => {
    person(101, "zoe");
    const r = await call("/api/session", { json: { github_token: "gho_zoe_token" } });
    expect(r.status).toBe(200);
    const j = (await r.json()) as { token: string; login: string };
    expect(j.login).toBe("zoe");
    expect((await call("/api/themes", { session: j.token })).status).toBe(200);
    expect((await call("/api/session", { json: { github_token: "gho_nobody_at_all" } })).status).toBe(401);
    person(102, "spammer");
    await env.DB.prepare("INSERT INTO bans (github_id, login, created_at) VALUES (102, 'spammer', 0)").run();
    expect((await call("/api/session", { json: { github_token: "gho_spammer_token" } })).status).toBe(403);
  });

  it("refuses forged and missing sessions", async () => {
    const real = await sessionFor(103, "amy");
    const forged = real.slice(0, -4) + (real.endsWith("AAAA") ? "BBBB" : "AAAA");
    expect((await call("/api/themes", { session: forged, method: "POST", body: await themeFile() })).status).toBe(401);
    expect((await call("/api/themes", { method: "POST", body: await themeFile() })).status).toBe(401);
  });
});

describe("uploading", () => {
  it("puts a theme in the review queue, where nobody can download it", async () => {
    const session = await sessionFor(201, "ann");
    const r = await call("/api/themes", { session, body: await themeFile(themeJSON({ name: "Queue Test", "background-image": "background.png" }), { "background.png": png(64, 32) }) });
    expect(r.status).toBe(202);
    const j = (await r.json()) as { id: string; status: string; message: string };
    expect(j).toMatchObject({ id: "queue-test", status: "pending" });
    expect(j.message).toMatch(/once it's approved/);
    expect((await listed()).map((t) => t.id)).not.toContain("queue-test");
    expect((await call("/api/themes/queue-test/file")).status).toBe(404);
    expect((await call("/api/themes/queue-test/preview")).status).toBe(404);
    expect(await env.FILES.head("pending/queue-test/background.png")).not.toBeNull();
    expect(await env.FILES.head("public/queue-test/background.png")).toBeNull();
  });

  it("says what's wrong with a bad theme file", async () => {
    const session = await sessionFor(202, "bob");
    const bad = await call("/api/themes", { session, body: await themeFile(themeJSON({ script: "x" })), ip: "198.51.100.2" });
    expect(bad.status).toBe(422);
    expect(((await bad.json()) as { error: string }).error).toMatch(/setting themes don't have/);
    const big = await call("/api/themes", { session, body: new Uint8Array(10), headers: { "Content-Length": String(6 * 1024 * 1024) }, ip: "198.51.100.2" });
    expect(big.status).toBe(413);
  });

  it("keeps new GitHub accounts and banned ones out", async () => {
    expect((await call("/api/themes", { session: await sessionFor(203, "newbie", 2), body: await themeFile() })).status).toBe(403);
    await env.DB.prepare("INSERT INTO bans (github_id, login, created_at) VALUES (204, 'gone', 0)").run();
    expect((await call("/api/themes", { session: await sessionFor(204, "gone"), body: await themeFile() })).status).toBe(403);
  });

  it("limits uploads for each account and each address", async () => {
    const session = await sessionFor(205, "busy");
    for (let i = 0; i < 5; i++) {
      const r = await call("/api/themes", { session, body: await themeFile(themeJSON({ name: `Busy ${i}` })), ip: "198.51.100.5" });
      expect(r.status).toBe(202);
    }
    const sixth = await call("/api/themes", { session, body: await themeFile(themeJSON({ name: "Busy 6" })), ip: "198.51.100.6" });
    expect(sixth.status).toBe(429);
    // Another account from the same address is limited too.
    const other = await call("/api/themes", { session: await sessionFor(206, "friend"), body: await themeFile(themeJSON({ name: "Friend" })), ip: "198.51.100.5" });
    expect(other.status).toBe(429);
  });

  it("refuses uploads while the review queue is full", async () => {
    const r = await call("/api/themes", { session: await sessionFor(207, "late"), body: await themeFile(themeJSON({ name: "Late" })), env: { PENDING_MAX_THEMES: "0" } });
    expect(r.status).toBe(503);
  });

  it("replaces a theme still waiting when it's sent again", async () => {
    const session = await sessionFor(208, "redo");
    await call("/api/themes", { session, body: await themeFile(themeJSON({ name: "Redo" })), ip: "198.51.100.8" });
    const again = await call("/api/themes", { session, body: await themeFile(themeJSON({ name: "Redo", description: "v2" })), ip: "198.51.100.8" });
    expect(((await again.json()) as { id: string }).id).toBe("redo");
    const rows = await env.DB.prepare("SELECT description FROM themes WHERE owner_id = 208").all<{ description: string }>();
    expect(rows.results.map((r) => r.description)).toEqual(["v2"]);
  });
});

describe("the marketplace", () => {
  it("lists approved themes, serves their files and pictures, and counts installs once a day for each address", async () => {
    const id = await publish(301, "cat", themeJSON({ name: "Market Cat", "background-image": "background.png" }), { "background.png": png(80, 40) });
    expect(id).toBe("market-cat");
    const t = (await listed()).find((x) => x.id === id)!;
    expect(t).toMatchObject({ name: "Market Cat", author: "cat", likes: 0, installs: 0, image: "background.png", files: ["background.png"] });
    expect(await env.FILES.head(`pending/${id}/theme.solanumtheme`)).toBeNull();
    const file = await call(`/api/themes/${id}/file`);
    expect(file.status).toBe(200);
    expect(file.headers.get("Content-Type")).toBe("application/vnd.solanum.theme");
    await file.arrayBuffer();
    await (await call(`/api/themes/${id}/file`)).arrayBuffer();
    await (await call(`/api/themes/${id}/file`, { ip: "192.0.2.99" })).arrayBuffer();
    expect((await listed()).find((x) => x.id === id)!.installs).toBe(2);
    const pic = await call(`/api/themes/${id}/preview`);
    expect(pic.headers.get("Content-Type")).toBe("image/png");
    expect(new Uint8Array(await pic.arrayBuffer())).toEqual(png(80, 40));
    expect((await listed(undefined, "market c")).map((x) => x.id)).toEqual([id]);
    expect(await listed(undefined, "100%_nothing")).toEqual([]);
  });

  it("takes one like for each account", async () => {
    const id = await publish(302, "dee", themeJSON({ name: "Likeable" }));
    const a = await sessionFor(303, "fan"), b = await sessionFor(304, "fan2");
    expect((await call(`/api/themes/${id}/like`, { method: "POST" })).status).toBe(401);
    await call(`/api/themes/${id}/like`, { method: "POST", session: a });
    await call(`/api/themes/${id}/like`, { method: "POST", session: a });
    await call(`/api/themes/${id}/like`, { method: "POST", session: b });
    expect((await listed(a)).find((x) => x.id === id)).toMatchObject({ likes: 2, liked: true });
    await call(`/api/themes/${id}/like`, { method: "DELETE", session: a });
    expect((await listed(a)).find((x) => x.id === id)).toMatchObject({ likes: 1, liked: false });
  });

  it("updates an approved theme when its owner sends it again and that's approved", async () => {
    const id = await publish(305, "eve", themeJSON({ name: "Evolving", "background-image": "background.png" }), { "background.png": png(10, 10) });
    const r = await call("/api/themes", { session: await sessionFor(305, "eve"), body: await themeFile(themeJSON({ name: "Evolving", description: "Now with less picture" })), ip: "198.51.100.55" });
    const update = ((await r.json()) as { id: string; message: string });
    expect(update.id).not.toBe(id);
    expect(update.message).toMatch(/replaces your theme/);
    expect((await (await admin(`/admin/api/themes/${update.id}/approve`, { json: {} })).json())).toMatchObject({ id });
    const t = (await listed()).find((x) => x.id === id)!;
    expect(t).toMatchObject({ image: null, files: [] });
    expect((await listed()).some((x) => x.id === update.id)).toBe(false);
    expect(await env.FILES.head(`public/${id}/background.png`)).toBeNull();
  });
});

describe("reviewing", () => {
  it("is only for people Cloudflare Access lets through", async () => {
    expect((await call("/admin")).status).toBe(403);
    expect((await call("/admin", { headers: { "Cf-Access-Jwt-Assertion": await accessJWT({ aud: ["another-app"] }) } })).status).toBe(403);
    expect((await call("/admin", { headers: { "Cf-Access-Jwt-Assertion": await accessJWT({ exp: 1 }) } })).status).toBe(403);
    const forged = (await accessJWT()).replace(/\.[^.]+$/, ".AAAA");
    expect((await call("/admin", { headers: { "Cf-Access-Jwt-Assertion": forged } })).status).toBe(403);
    const page = await admin("/admin");
    expect(page.status).toBe(200);
    expect(await page.text()).toMatch(/waiting for review/);
    // A change needs the page's own header, which a form on another site can't send.
    expect((await call("/admin/api/themes/x/approve", { json: {}, headers: { "Cf-Access-Jwt-Assertion": await accessJWT() } })).status).toBe(403);
  });

  it("rejects, takes down and bans", async () => {
    const session = await sessionFor(401, "troll");
    const up = await call("/api/themes", { session, body: await themeFile(themeJSON({ name: "Rude", "background-image": "background.png" }), { "background.png": png(5, 5) }), ip: "198.51.100.40" });
    const id = ((await up.json()) as { id: string }).id;
    const queue = (await (await admin("/admin/api/queue")).json()) as { pending: { id: string }[] };
    expect(queue.pending.map((t) => t.id)).toContain(id);
    expect((await admin(`/admin/file/pending/${id}/background.png`)).status).toBe(200);
    expect((await admin(`/admin/api/themes/${id}/reject`, { json: { note: "no" } })).status).toBe(200);
    expect(await env.FILES.head(`pending/${id}/background.png`)).toBeNull();

    const shown = await publish(402, "meh", themeJSON({ name: "Reported" }));
    await call(`/api/themes/${shown}/report`, { json: { reason: "copies someone's art" } });
    await call(`/api/themes/${shown}/report`, { json: { reason: "again" } });
    const q2 = (await (await admin("/admin/api/queue")).json()) as { reported: { id: string; reports: number; reasons: string[] }[] };
    expect(q2.reported.find((t) => t.id === shown)).toMatchObject({ reports: 1, reasons: ["copies someone's art"] });
    await admin(`/admin/api/themes/${shown}/takedown`, { json: {} });
    expect((await call(`/api/themes/${shown}/file`)).status).toBe(404);
    expect((await listed()).some((t) => t.id === shown)).toBe(false);

    await call("/api/themes", { session, body: await themeFile(themeJSON({ name: "Rude 2" })), ip: "198.51.100.41" });
    expect((await admin("/admin/api/bans", { json: { github_id: 401, login: "troll", takedown: true } })).status).toBe(200);
    const left = await env.DB.prepare("SELECT status FROM themes WHERE owner_id = 401").all<{ status: string }>();
    expect(left.results.every((r) => r.status === "rejected")).toBe(true);
    expect((await call("/api/themes", { session, body: await themeFile(themeJSON({ name: "Rude 3" })), ip: "198.51.100.42" })).status).toBe(403);
  });
});

describe("housekeeping", () => {
  it("removes uploads nobody reviewed in 14 days", async () => {
    const session = await sessionFor(501, "slow");
    const r = await call("/api/themes", { session, body: await themeFile(themeJSON({ name: "Forgotten" })), ip: "198.51.100.50" });
    const id = ((await r.json()) as { id: string }).id;
    await tidy(env, Math.floor(Date.now() / 1000) + 15 * 86400);
    expect(await env.FILES.head(`pending/${id}/theme.solanumtheme`)).toBeNull();
    const row = await env.DB.prepare("SELECT status FROM themes WHERE id = ?").bind(id).first<{ status: string }>();
    expect(row?.status).toBe("expired");
  });

  it("serves the link page, which hands the link to Solanum", async () => {
    const r = await call("/t");
    expect(r.headers.get("Content-Security-Policy")).toMatch(/default-src 'none'/);
    expect(await r.text()).toMatch(/solanum:\/\/theme\//);
  });

  it("refuses zip bombs as uploads too", async () => {
    const bomb = await zip([{ name: "theme.json", data: new Uint8Array(3 * 1024 * 1024), deflate: true, claim: 100 }]);
    const r = await call("/api/themes", { session: await sessionFor(502, "boom"), body: bomb, ip: "198.51.100.51" });
    expect(r.status).toBe(422);
  });
});
