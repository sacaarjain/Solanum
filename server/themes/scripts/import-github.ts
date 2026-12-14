// One time, after deploying: the themes already in the GitHub repository (sacaarjain/solanum-themes), packed as theme
// files, checked by the service's own rules, and put in the marketplace as approved, so it isn't empty on day one.
//
//   node scripts/import-github.ts              writes import-out/ and prints what it would run
//   node scripts/import-github.ts --remote     also puts them in your deployed D1 and R2 (with wrangler)
//   node scripts/import-github.ts --local      the same for `wrangler dev`'s local copies
//   --source <url or folder>                   another copy of the repository (default: GitHub's)
//   --persist-to <folder>                      with --local, where `wrangler dev --persist-to` keeps its copies
//
// Needs Node 22.18 or later (it runs this TypeScript as it is). Run it again and it replaces what it imported.

import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { deflateRawSync } from "node:zlib";
import { crc32, listMeta, picture, readThemeFile, slug } from "../src/theme.ts";

const args = process.argv.slice(2);
const target = args.includes("--remote") ? "--remote" : args.includes("--local") ? "--local" : null;
const sourceAt = args.indexOf("--source");
const source = (sourceAt >= 0 ? args[sourceAt + 1] : "https://raw.githubusercontent.com/sacaarjain/solanum-themes/main/").replace(/\/?$/, "/");
const persistAt = args.indexOf("--persist-to");
const persist = persistAt >= 0 ? ["--persist-to", args[persistAt + 1]] : [];
const out = resolve("import-out");
const bucket = "solanum-themes", database = "solanum-themes";

async function get(path: string): Promise<Uint8Array> {
  if (!/^https?:/.test(source)) return new Uint8Array(readFileSync(join(source, path)));
  const r = await fetch(source + path.split("/").map(encodeURIComponent).join("/"));
  if (!r.ok) throw new Error(`${path}: ${r.status}`);
  return new Uint8Array(await r.arrayBuffer());
}

function zip(items: { name: string; data: Uint8Array; deflate: boolean }[]): Uint8Array {
  const body: Buffer[] = [], central: Buffer[] = [];
  let offset = 0;
  for (const it of items) {
    const name = Buffer.from(it.name), packed = it.deflate ? deflateRawSync(it.data) : Buffer.from(it.data);
    const common = (b: Buffer, at: number) => {
      b.writeUInt16LE(20, at); b.writeUInt16LE(0x0800, at + 2); b.writeUInt16LE(it.deflate ? 8 : 0, at + 4); b.writeUInt16LE(0, at + 6);
      b.writeUInt16LE(0x21, at + 8); b.writeUInt32LE(crc32(it.data), at + 10); b.writeUInt32LE(packed.length, at + 14);
      b.writeUInt32LE(it.data.length, at + 18); b.writeUInt16LE(name.length, at + 22); b.writeUInt16LE(0, at + 24);
    };
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    common(local, 4);
    body.push(local, name, packed);
    const c = Buffer.alloc(46);
    c.writeUInt32LE(0x02014b50, 0);
    c.writeUInt16LE(20, 4);
    common(c, 6);
    c.writeUInt32LE(offset, 42);
    central.push(c, name);
    offset += 30 + name.length + packed.length;
  }
  const cd = Buffer.concat(central), end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(items.length, 8);
  end.writeUInt16LE(items.length, 10);
  end.writeUInt32LE(cd.length, 12);
  end.writeUInt32LE(offset, 16);
  return new Uint8Array(Buffer.concat([...body, cd, end]));
}

const KEYS = new Set(["name", "author", "description", "background", "background2", "foreground", "cursor", "selection", "accent", "chrome",
  "ansi", "icon", "background-image", "background-image-blur", "background-image-tint"]);
const sql = (v: unknown) => (v === null ? "NULL" : typeof v === "number" ? String(v) : "'" + String(v).replace(/'/g, "''") + "'");

const index = JSON.parse(new TextDecoder().decode(await get("index.json"))) as { themes: { id: string; name: string; author?: string; files: string[] }[] };
rmSync(out, { recursive: true, force: true });
mkdirSync(out, { recursive: true });
const statements: string[] = [];
const puts: [string, string][] = [];
for (const t of index.themes) {
  try {
    const raw = JSON.parse(new TextDecoder().decode(await get(`${t.id}/theme.json`))) as Record<string, unknown>;
    const json: Record<string, unknown> = Object.fromEntries(Object.entries(raw).filter(([k]) => KEYS.has(k)));
    if (!json.author && t.author) json.author = t.author;
    const items = [] as { name: string; data: Uint8Array; deflate: boolean }[];
    for (const [key, base] of [["background-image", "background"], ["icon", "icon"]] as const) {
      const v = json[key];
      if (typeof v !== "string" || v.startsWith("planet:") || v === "flower" || v === "none") continue;
      const data = await get(`${t.id}/${v}`), kind = picture(data);
      if (!kind) throw new Error(`${v} isn't a PNG or JPEG of a sane size`);
      json[key] = `${base}.${kind.ext}`;
      items.push({ name: json[key] as string, data, deflate: false });
    }
    const file = zip([{ name: "theme.json", data: new TextEncoder().encode(JSON.stringify({ ...json, format: 1 }, null, 2)), deflate: true }, ...items]);
    const checked = await readThemeFile(file);
    const id = slug(checked.json.name as string);
    mkdirSync(join(out, id), { recursive: true });
    writeFileSync(join(out, id, "theme.solanumtheme"), file);
    puts.push([`public/${id}/theme.solanumtheme`, join(out, id, "theme.solanumtheme")]);
    for (const p of checked.pictures) {
      writeFileSync(join(out, id, p.name), p.data);
      puts.push([`public/${id}/${p.name}`, join(out, id, p.name)]);
    }
    const author = String(json.author ?? t.author ?? "solanum-themes").slice(0, 40);
    statements.push(`INSERT OR REPLACE INTO themes (id, status, name, author, description, meta, owner_id, owner_login, bytes, created_at, reviewed_at, review_note) VALUES (${[
      id, "approved", checked.json.name, author, checked.json.description ?? "", JSON.stringify(listMeta(checked)), 0, author, file.length,
      Math.floor(Date.now() / 1000), Math.floor(Date.now() / 1000), "imported from GitHub",
    ].map(sql).join(", ")});`);
    console.log(`✓ ${id}${checked.pictures.length ? ` (${checked.pictures.map((p) => p.name).join(", ")})` : ""}`);
  } catch (e) {
    console.log(`✗ ${t.id}: ${(e as Error).message} (left out)`);
  }
}
writeFileSync(join(out, "import.sql"), statements.join("\n") + "\n");

const commands: string[][] = [
  ...puts.map(([key, file]) => ["wrangler", "r2", "object", "put", `${bucket}/${key}`, "--file", file, ...(target ? [target] : ["--remote"]), ...persist]),
  ["wrangler", "d1", "execute", database, "--file", join(out, "import.sql"), "--yes", ...(target ? [target] : ["--remote"]), ...persist],
];
if (!target) {
  console.log(`\nWrote ${statements.length} themes to ${out}. To put them in the marketplace, run again with --remote, or:\n`);
  for (const c of commands) console.log("  npx " + c.join(" "));
} else {
  for (const c of commands) execFileSync("npx", c, { stdio: "inherit" });
  console.log(`\nImported ${statements.length} themes.`);
}
