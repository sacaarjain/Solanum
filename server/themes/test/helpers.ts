// Theme files, sessions and Access headers for the tests, and stand-ins for GitHub and Cloudflare Access.

import { createExecutionContext, env, waitOnExecutionContext } from "cloudflare:test";
import { b64url, forgetAccessCerts, outside, signSession, type GitHubUser } from "../src/auth";
import worker, { type Env } from "../src/index";
import { crc32 } from "../src/theme";

export const ANSI = Array.from({ length: 16 }, (_, i) => "#" + (i * 16).toString(16).padStart(2, "0").toUpperCase() + "4080");

export function themeJSON(extra: Record<string, unknown> = {}): Record<string, unknown> {
  return { name: "Hyper Light", background: "#101010", foreground: "#EEEEEE", accent: "#FF00AA", ansi: ANSI, format: 1, ...extra };
}

export function png(w: number, h: number): Uint8Array {
  const b = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52, 0, 0, 0, 0, 0, 0, 0, 0, 8, 6, 0, 0, 0, 0, 0, 0, 0]);
  new DataView(b.buffer).setUint32(16, w);
  new DataView(b.buffer).setUint32(20, h);
  return b;
}

export async function deflateRaw(data: Uint8Array): Promise<Uint8Array> {
  const s = new Blob([data]).stream().pipeThrough(new CompressionStream("deflate-raw"));
  return new Uint8Array(await new Response(s).arrayBuffer());
}

export interface Item {
  name: string;
  data: Uint8Array;
  deflate?: boolean;
  /** A size to claim instead of the real one (a zip bomb's lie). */
  claim?: number;
  flags?: number;
}

/** A zip, as the app's ZipArchive writes them (or with the lies an attacker's would tell). */
export async function zip(items: Item[]): Promise<Uint8Array> {
  const out: number[] = [], central: number[] = [];
  const u16 = (a: number[], v: number) => a.push(v & 255, (v >> 8) & 255);
  const u32 = (a: number[], v: number) => { u16(a, v & 0xffff); u16(a, Math.floor(v / 65536) & 0xffff); };
  for (const it of items) {
    const name = new TextEncoder().encode(it.name);
    const packed = it.deflate ? await deflateRaw(it.data) : it.data;
    const offset = out.length;
    const common = (a: number[]) => {
      u16(a, 20); u16(a, 0x0800 | (it.flags ?? 0)); u16(a, it.deflate ? 8 : 0); u16(a, 0); u16(a, 0x21);
      u32(a, crc32(it.data)); u32(a, packed.length); u32(a, it.claim ?? it.data.length); u16(a, name.length); u16(a, 0);
    };
    u32(out, 0x04034b50); common(out); out.push(...name, ...packed);
    u32(central, 0x02014b50); u16(central, 20); common(central); u16(central, 0); u16(central, 0); u16(central, 0); u32(central, 0); u32(central, offset);
    central.push(...name);
  }
  const cd = out.length;
  out.push(...central);
  u32(out, 0x06054b50); u16(out, 0); u16(out, 0); u16(out, items.length); u16(out, items.length); u32(out, central.length); u32(out, cd); u16(out, 0);
  return new Uint8Array(out);
}

export async function themeFile(json = themeJSON(), pictures: Record<string, Uint8Array> = {}): Promise<Uint8Array> {
  return zip([{ name: "theme.json", data: new TextEncoder().encode(JSON.stringify(json)), deflate: true },
    ...Object.entries(pictures).map(([name, data]) => ({ name, data }))]);
}

// MARK: People

const DAY = 86400;
export const users = new Map<string, GitHubUser>();
outside.githubUser = async (token) => users.get(token) ?? null;

export function person(id: number, login: string, ageDays = 400): GitHubUser {
  const u = { id, login, created_at: new Date(Date.now() - ageDays * DAY * 1000).toISOString() };
  users.set("gho_" + login + "_token", u);
  return u;
}

export async function sessionFor(id: number, login: string, ageDays = 400): Promise<string> {
  const now = Math.floor(Date.now() / 1000);
  return signSession({ uid: id, login, born: now - ageDays * DAY, exp: now + 30 * DAY }, env.SESSION_SECRET);
}

// MARK: Cloudflare Access

let keys: CryptoKeyPair | null = null;

async function accessKeys(): Promise<CryptoKeyPair> {
  if (keys) return keys;
  keys = (await crypto.subtle.generateKey(
    { name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" }, true, ["sign", "verify"],
  )) as CryptoKeyPair;
  const jwk = (await crypto.subtle.exportKey("jwk", keys.publicKey)) as JsonWebKey & { kid?: string };
  jwk.kid = "test-key";
  outside.accessCerts = async () => [jwk];
  forgetAccessCerts();
  return keys;
}

export async function accessJWT(claims: Record<string, unknown> = {}): Promise<string> {
  const k = await accessKeys();
  const enc = new TextEncoder();
  const now = Math.floor(Date.now() / 1000);
  const h = b64url(enc.encode(JSON.stringify({ alg: "RS256", kid: "test-key", typ: "JWT" })));
  const p = b64url(enc.encode(JSON.stringify({ aud: ["test-aud"], email: "me@example.com", exp: now + 600, iat: now, iss: "https://team.cloudflareaccess.com", ...claims })));
  const sig = new Uint8Array(await crypto.subtle.sign("RSASSA-PKCS1-v1_5", k.privateKey, enc.encode(`${h}.${p}`)));
  return `${h}.${p}.${b64url(sig)}`;
}

// MARK: Calling the Worker

export interface Call {
  method?: string;
  session?: string;
  body?: BodyInit | null;
  json?: unknown;
  ip?: string;
  headers?: Record<string, string>;
  env?: Partial<Env>;
}

export async function call(path: string, o: Call = {}): Promise<Response> {
  const headers: Record<string, string> = { "CF-Connecting-IP": o.ip ?? "203.0.113.7", ...o.headers };
  if (o.session) headers.Authorization = "Bearer " + o.session;
  let body = o.body ?? null;
  if (o.json !== undefined) { body = JSON.stringify(o.json); headers["Content-Type"] = "application/json"; }
  const req = new Request("https://themes.test" + path, { method: o.method ?? (body ? "POST" : "GET"), headers, body });
  const ctx = createExecutionContext();
  const res = await worker.fetch(req, { ...env, ...o.env } as Env, ctx);
  await waitOnExecutionContext(ctx);
  return res;
}

export async function admin(path: string, o: Call = {}): Promise<Response> {
  return call(path, { ...o, headers: { "Cf-Access-Jwt-Assertion": await accessJWT(), "X-Solanum-Admin": "1", ...o.headers } });
}

/** Uploads a theme as `login` and approves it; its id. */
export async function publish(id: number, login: string, json = themeJSON(), pictures: Record<string, Uint8Array> = {}): Promise<string> {
  const r = await call("/api/themes", { session: await sessionFor(id, login), body: await themeFile(json, pictures), ip: `198.51.100.${id % 250}` });
  const j = (await r.json()) as { id: string };
  if (r.status !== 202) throw new Error("upload failed: " + JSON.stringify(j));
  const a = await admin(`/admin/api/themes/${j.id}/approve`, { json: {} });
  if (a.status !== 200) throw new Error("approve failed: " + (await a.text()));
  return ((await a.json()) as { id: string }).id;
}
