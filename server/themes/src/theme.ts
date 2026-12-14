// A theme file (.solanumtheme: a zip of theme.json and the pictures it names), read and checked by the same rules as
// the app's (Sources/Core/ThemePackFile.swift): anything a rule there refuses, this refuses too. Everything here
// treats the upload as hostile: sizes are checked before anything is unpacked, and unpacking stops at the size the
// zip declared, so a zip bomb goes no further than a few kilobytes.

export const MAX_PICTURES = 3;
export const MAX_BYTES = 5 * 1024 * 1024;
export const MAX_JSON_BYTES = 64 * 1024;
export const MAX_PICTURE_SIDE = 8192;
export const FORMAT = 1;

export class Problem extends Error {}

export interface Picture {
  name: string;
  ext: "png" | "jpg";
  width: number;
  height: number;
  data: Uint8Array;
}

export interface ThemeFile {
  json: Record<string, unknown>;
  pictures: Picture[];
}

const KEYS = new Set([
  "name", "author", "description", "background", "background2", "foreground", "cursor", "selection", "accent", "chrome",
  "ansi", "icon", "background-image", "background-image-blur", "background-image-tint", "format",
]);

export function isColor(v: unknown): boolean {
  return typeof v === "string" && /^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$/.test(v);
}

function plainText(v: unknown, max: number, required: boolean): boolean {
  if (v === undefined) return !required;
  if (typeof v !== "string") return false;
  if (required && v.trim() === "") return false;
  // The app counts characters (grapheme clusters); counting code points can only be stricter.
  return [...v].length <= max && !/[\u0000-\u001f\u007f]/.test(v);
}

export function isPictureName(s: string, base: "background" | "icon"): boolean {
  return s === `${base}.png` || s === `${base}.jpg`;
}

function isPlanet(s: string): boolean {
  return /^planet:[A-Za-z0-9 '\-]{1,40}$/.test(s);
}

/** What's wrong with a theme's JSON, or null when nothing is. */
export function problem(j: Record<string, unknown>): string | null {
  const extra = Object.keys(j).filter((k) => !KEYS.has(k)).sort()[0];
  if (extra !== undefined) return `It has a setting themes don't have (${extra.slice(0, 40)}).`;
  if (!plainText(j.name, 60, true)) return "Its name is missing or longer than 60 letters.";
  if (!plainText(j.author, 40, false)) return "Its author's name is longer than 40 letters.";
  if (!plainText(j.description, 200, false)) return "Its description is longer than 200 letters.";
  for (const key of ["background", "foreground"]) {
    if (!isColor(j[key])) return `Its ${key} color is missing or isn't a color (#RRGGBB).`;
  }
  for (const key of ["background2", "cursor", "selection", "accent", "chrome"]) {
    if (j[key] !== undefined && !isColor(j[key])) return `Its ${key} color isn't a color (#RRGGBB).`;
  }
  if (!Array.isArray(j.ansi) || j.ansi.length !== 16 || !j.ansi.every(isColor)) return "It needs its 16 terminal colors.";
  if (j.icon !== undefined) {
    const s = j.icon;
    if (typeof s !== "string" || !(s === "flower" || s === "none" || isPictureName(s, "icon") || isPlanet(s))) {
      return "Its icon isn't one Solanum has.";
    }
  }
  if (j["background-image"] !== undefined) {
    const s = j["background-image"];
    if (typeof s !== "string" || !isPictureName(s, "background")) return "Its background picture isn't named as a theme file names it.";
  }
  for (const [key, top] of [["background-image-blur", 100], ["background-image-tint", 0.95]] as const) {
    const n = j[key];
    if (n !== undefined && (typeof n !== "number" || !(n >= 0 && n <= top))) return `Its ${key} is out of range.`;
  }
  if (j.format !== undefined) {
    if (typeof j.format !== "number" || !Number.isInteger(j.format) || j.format < 1) return "It isn't a theme file.";
    if (j.format > FORMAT) return "It was made by a newer Solanum than this service knows.";
  }
  return null;
}

/** A picture's kind and size from its bytes, or null if it isn't a PNG or JPEG of a sane size. */
export function picture(b: Uint8Array): { ext: "png" | "jpg"; width: number; height: number } | null {
  const be16 = (i: number) => (b[i] << 8) | b[i + 1];
  let found: { ext: "png" | "jpg"; width: number; height: number } | null = null;
  const png = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
  if (b.length >= 24 && png.every((v, i) => b[i] === v) && b[12] === 0x49 && b[13] === 0x48 && b[14] === 0x44 && b[15] === 0x52) {
    found = { ext: "png", width: be16(16) * 65536 + be16(18), height: be16(20) * 65536 + be16(22) };
  } else if (b.length >= 4 && b[0] === 0xff && b[1] === 0xd8 && b[2] === 0xff) {
    let i = 2;
    const end = Math.min(b.length, 256 * 1024);
    while (i + 9 < end && b[i] === 0xff) {
      const marker = b[i + 1];
      if (marker === 0xff) { i += 1; continue; }
      if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc) {
        found = { ext: "jpg", width: be16(i + 7), height: be16(i + 5) };
        break;
      }
      i += 2 + be16(i + 2);
    }
  }
  if (!found || found.width < 1 || found.height < 1 || found.width > MAX_PICTURE_SIDE || found.height > MAX_PICTURE_SIDE) return null;
  return found;
}

// MARK: Zip

const CRC_TABLE = (() => {
  const t = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    t[n] = c >>> 0;
  }
  return t;
})();

export function crc32(b: Uint8Array): number {
  let c = 0xffffffff;
  for (let i = 0; i < b.length; i++) c = CRC_TABLE[(c ^ b[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

/** Raw deflate data unpacked, stopping (and refusing) past `limit` bytes. */
async function inflate(data: Uint8Array, limit: number): Promise<Uint8Array> {
  const stream = new Blob([data]).stream().pipeThrough(new DecompressionStream("deflate-raw"));
  const reader = stream.getReader();
  const out = new Uint8Array(limit);
  let n = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (n + value.length > limit) throw new Problem("It's bigger than it says it is.");
      out.set(value, n);
      n += value.length;
    }
  } catch (e) {
    await reader.cancel().catch(() => {});
    if (e instanceof Problem) throw e;
    throw new Problem("It isn't a theme file Solanum can read (the zip is damaged).");
  }
  return out.subarray(0, n);
}

export interface ZipEntry {
  name: string;
  data: Uint8Array;
}

export async function readZip(b: Uint8Array, maxEntries: number, maxTotal: number): Promise<ZipEntry[]> {
  const bad = new Problem("It isn't a theme file Solanum can read (the zip is damaged).");
  const u16 = (i: number) => b[i] | (b[i + 1] << 8);
  const u32 = (i: number) => (u16(i) + u16(i + 2) * 65536);
  if (b.length < 22) throw bad;
  let end = -1;
  for (let i = b.length - 22; i >= Math.max(0, b.length - 22 - 65535); i--) {
    if (b[i] === 0x50 && b[i + 1] === 0x4b && b[i + 2] === 5 && b[i + 3] === 6) { end = i; break; }
  }
  if (end < 0) throw bad;
  const count = u16(end + 10), cdSize = u32(end + 12), cdOffset = u32(end + 16);
  if (u16(end + 4) !== 0 || u16(end + 6) !== 0 || count !== u16(end + 8) || cdOffset + cdSize > end) throw bad;
  if (count > maxEntries) throw new Problem(`It holds more files than a theme can (${count}).`);
  const entries: ZipEntry[] = [];
  const names = new Set<string>();
  let total = 0;
  let p = cdOffset;
  for (let k = 0; k < count; k++) {
    if (p + 46 > end || u32(p) !== 0x02014b50) throw bad;
    const flags = u16(p + 8), method = u16(p + 10), crc = u32(p + 16);
    const csize = u32(p + 20), usize = u32(p + 24), nlen = u16(p + 28), elen = u16(p + 30), clen = u16(p + 32);
    const local = u32(p + 42);
    if (p + 46 + nlen > end) throw bad;
    const name = new TextDecoder().decode(b.subarray(p + 46, p + 46 + nlen));
    p += 46 + nlen + elen + clen;
    if (flags & 1) throw new Problem("It's encrypted.");
    if (method !== 0 && method !== 8) throw new Problem("It's packed in a way Solanum doesn't read.");
    if (csize === 0xffffffff || usize === 0xffffffff) throw bad;
    if (!name || /[/\\:]/.test(name) || name.startsWith(".") || [...name].length > 100 || names.has(name.toLowerCase())) {
      throw new Problem(`It holds something besides a theme (${name.slice(0, 60)}).`);
    }
    names.add(name.toLowerCase());
    total += usize;
    if (total > maxTotal) throw new Problem("It's bigger than a theme can be.");
    if (local + 30 > cdOffset || u32(local) !== 0x04034b50) throw bad;
    const start = local + 30 + u16(local + 26) + u16(local + 28);
    if (start + csize > cdOffset) throw bad;
    const packed = b.subarray(start, start + csize);
    let raw: Uint8Array;
    if (method === 0) {
      if (csize !== usize) throw bad;
      raw = packed;
    } else {
      raw = await inflate(packed, usize);
      if (raw.length !== usize) throw bad;
    }
    if (crc32(raw) !== crc) throw bad;
    entries.push({ name, data: raw });
  }
  return entries;
}

/** A theme file read and checked: only theme.json and the pictures it names, each a real PNG or JPEG. */
export async function readThemeFile(b: Uint8Array): Promise<ThemeFile> {
  const entries = await readZip(b, 1 + MAX_PICTURES, MAX_BYTES + MAX_JSON_BYTES);
  const theme = entries.find((e) => e.name === "theme.json");
  let j: unknown;
  try {
    if (!theme || theme.data.length > MAX_JSON_BYTES) throw new Error();
    j = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(theme.data));
  } catch {
    throw new Problem("It isn't a theme file (it has no theme.json).");
  }
  if (typeof j !== "object" || j === null || Array.isArray(j)) throw new Problem("It isn't a theme file (it has no theme.json).");
  const json = j as Record<string, unknown>;
  const why = problem(json);
  if (why) throw new Problem(why);
  const named = [json["background-image"], json.icon].filter(
    (v): v is string => typeof v === "string" && (isPictureName(v, "background") || isPictureName(v, "icon")),
  );
  const pictures: Picture[] = [];
  let total = 0;
  for (const e of entries) {
    if (e.name === "theme.json") continue;
    if (!named.includes(e.name)) throw new Problem(`It holds a file its theme doesn't use (${e.name.slice(0, 60)}).`);
    const kind = picture(e.data);
    if (!kind || !e.name.endsWith("." + kind.ext)) throw new Problem(`Its picture ${e.name} isn't the PNG or JPEG it says it is.`);
    total += e.data.length;
    if (total > MAX_BYTES) throw new Problem(`Its pictures come to more than ${MAX_BYTES / 1024 / 1024} MB.`);
    pictures.push({ name: e.name, ...kind, data: e.data });
  }
  const missing = named.find((n) => !pictures.some((p) => p.name === n));
  if (missing) throw new Problem(`Its picture ${missing} is missing from the file.`);
  delete json.format;
  return { json, pictures };
}

/** A name as an id: lowercase letters and digits, words joined by dashes (as the app's ThemeMarketplace.slug). */
export function slug(name: string): string {
  let out = "";
  for (const ch of name.toLowerCase()) {
    if (/[\p{L}\p{N}]/u.test(ch)) out += ch;
    else if (out && !out.endsWith("-")) out += "-";
  }
  out = out.replace(/-+$/, "");
  // Only plain letters in ids, so they stay safe in paths and links.
  out = out.normalize("NFKD").replace(/[^a-z0-9-]/g, "").replace(/-+/g, "-").replace(/^-|-$/g, "").slice(0, 48);
  return out || "theme";
}

/** What the list shows of a theme: its colors, and which pictures it has. */
export function listMeta(f: ThemeFile): Record<string, unknown> {
  const j = f.json;
  const bg = j.background as string;
  return {
    background: bg,
    background2: j.background2 ?? null,
    foreground: j.foreground,
    accent: j.accent ?? null,
    ansi: j.ansi,
    dark: luminance(bg) < 0.5,
    image: typeof j["background-image"] === "string" ? j["background-image"] : null,
    files: f.pictures.map((p) => p.name),
  };
}

function luminance(hex: string): number {
  let h = hex.slice(1);
  if (h.length === 3) h = [...h].map((c) => c + c).join("");
  const v = parseInt(h.slice(0, 6), 16);
  return (0.2126 * ((v >> 16) & 255) + 0.7152 * ((v >> 8) & 255) + 0.0722 * (v & 255)) / 255;
}
