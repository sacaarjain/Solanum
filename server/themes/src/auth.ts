// Who's asking. People sign in with GitHub in the app (the device flow); the app sends the GitHub token here once, it's
// checked with GitHub's /user, and the person gets this service's own session: their GitHub id and login, signed with
// SESSION_SECRET (HMAC-SHA256). The token itself isn't kept. /admin is behind Cloudflare Access, whose signed header
// is checked here too (against the team's public keys), so the Worker never trusts a path alone.

export interface Session {
  uid: number;
  login: string;
  /** When their GitHub account was made (seconds), for the youngest accounts' upload rule. */
  born: number;
  exp: number;
}

export interface GitHubUser {
  id: number;
  login: string;
  created_at: string;
}

/** Calls out of the Worker, replaced in tests. */
export const outside = {
  async githubUser(token: string): Promise<GitHubUser | null> {
    const r = await fetch("https://api.github.com/user", {
      headers: { Authorization: `Bearer ${token}`, Accept: "application/vnd.github+json", "User-Agent": "solanum-themes" },
    });
    if (r.status !== 200) return null;
    const j = (await r.json()) as Partial<GitHubUser>;
    return typeof j.id === "number" && typeof j.login === "string" ? { id: j.id, login: j.login, created_at: j.created_at ?? "" } : null;
  },
  async accessCerts(teamDomain: string): Promise<JsonWebKey[]> {
    const r = await fetch(`https://${teamDomain}/cdn-cgi/access/certs`);
    if (r.status !== 200) return [];
    return ((await r.json()) as { keys?: JsonWebKey[] }).keys ?? [];
  },
};

const enc = new TextEncoder();

export function b64url(bytes: Uint8Array): string {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function fromB64url(s: string): Uint8Array | null {
  if (!/^[A-Za-z0-9_-]*$/.test(s)) return null;
  try {
    const bin = atob(s.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((s.length + 3) % 4));
    return Uint8Array.from(bin, (c) => c.charCodeAt(0));
  } catch {
    return null;
  }
}

async function hmacKey(secret: string): Promise<CryptoKey> {
  return crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"]);
}

export async function signSession(s: Session, secret: string): Promise<string> {
  const body = b64url(enc.encode(JSON.stringify(s)));
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", await hmacKey(secret), enc.encode(body)));
  return `${body}.${b64url(mac)}`;
}

export async function readSession(token: string | null, secret: string, now = Date.now() / 1000): Promise<Session | null> {
  if (!token || !secret) return null;
  const [body, mac, extra] = token.split(".");
  if (!body || !mac || extra !== undefined) return null;
  const sig = fromB64url(mac);
  if (!sig) return null;
  if (!(await crypto.subtle.verify("HMAC", await hmacKey(secret), sig, enc.encode(body)))) return null;
  try {
    const s = JSON.parse(new TextDecoder().decode(fromB64url(body) ?? new Uint8Array())) as Session;
    if (typeof s.uid !== "number" || typeof s.login !== "string" || typeof s.exp !== "number" || s.exp < now) return null;
    return s;
  } catch {
    return null;
  }
}

export function bearer(req: Request): string | null {
  const h = req.headers.get("Authorization") ?? "";
  return h.startsWith("Bearer ") ? h.slice(7).trim() : null;
}

/** A hash that stands for something private (an address) without keeping it. */
export async function privateHash(secret: string, ...parts: string[]): Promise<string> {
  const mac = await crypto.subtle.sign("HMAC", await hmacKey(secret), enc.encode(parts.join("\u0000")));
  return b64url(new Uint8Array(mac).subarray(0, 16));
}

// MARK: Cloudflare Access

let certCache: { at: number; domain: string; keys: JsonWebKey[] } | null = null;

export function forgetAccessCerts(): void {
  certCache = null;
}

/** The email of the person Cloudflare Access let through to /admin, or null if the header isn't valid for this app. */
export async function accessUser(req: Request, teamDomain: string, aud: string, now = Date.now() / 1000): Promise<string | null> {
  const jwt = req.headers.get("Cf-Access-Jwt-Assertion");
  if (!jwt || !teamDomain || !aud) return null;
  const [h, p, s] = jwt.split(".");
  if (!h || !p || !s) return null;
  let header: { alg?: string; kid?: string }, payload: { aud?: string | string[]; exp?: number; nbf?: number; iss?: string; email?: string };
  try {
    header = JSON.parse(new TextDecoder().decode(fromB64url(h)!));
    payload = JSON.parse(new TextDecoder().decode(fromB64url(p)!));
  } catch {
    return null;
  }
  if (header.alg !== "RS256") return null;
  const auds = Array.isArray(payload.aud) ? payload.aud : [payload.aud];
  if (!auds.includes(aud) || typeof payload.exp !== "number" || payload.exp < now || (payload.nbf ?? 0) > now + 60) return null;
  if (payload.iss !== `https://${teamDomain}`) return null;
  if (!certCache || certCache.domain !== teamDomain || now - certCache.at > 3600 || !certCache.keys.some((k) => (k as { kid?: string }).kid === header.kid)) {
    certCache = { at: now, domain: teamDomain, keys: await outside.accessCerts(teamDomain) };
  }
  const jwk = certCache.keys.find((k) => (k as { kid?: string }).kid === header.kid);
  const sig = fromB64url(s);
  if (!jwk || !sig) return null;
  try {
    const key = await crypto.subtle.importKey("jwk", jwk, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["verify"]);
    const ok = await crypto.subtle.verify("RSASSA-PKCS1-v1_5", key, sig, enc.encode(`${h}.${p}`));
    return ok ? payload.email ?? "admin" : null;
  } catch {
    return null;
  }
}
