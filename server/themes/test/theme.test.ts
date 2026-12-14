import { describe, expect, it } from "vitest";
import { picture, problem, readThemeFile, slug } from "../src/theme";
import { ANSI, png, themeFile, themeJSON, zip } from "./helpers";

const enc = new TextEncoder();
const jpeg = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 0, 4, 0, 0, 0xff, 0xc0, 0, 11, 8, 0x01, 0x2c, 0x02, 0x58, 3, 1, 0x22, 0, 0, 0xff, 0xd9]);

async function refused(file: Uint8Array): Promise<string> {
  try {
    await readThemeFile(file);
    return "";
  } catch (e) {
    return (e as Error).message;
  }
}

describe("the theme rules (the same as the app's)", () => {
  it("takes a plain theme and one with every setting", () => {
    expect(problem(themeJSON())).toBeNull();
    expect(problem(themeJSON({
      author: "zoe", description: "Pink and teal.", background2: "#000", cursor: "#FFFFFF", selection: "#FFFFFF66", chrome: "#112233",
      icon: "planet:Timber Hearth", "background-image": "background.jpg", "background-image-blur": 0, "background-image-tint": 0.7,
    }))).toBeNull();
  });

  it("refuses unknown keys, bad colors, long text and odd pictures", () => {
    expect(problem(themeJSON({ script: "rm -rf /" }))).toMatch(/setting themes don't have/);
    expect(problem(themeJSON({ cursor: "red" }))).toMatch(/cursor/);
    expect(problem(themeJSON({ name: "n".repeat(61) }))).toMatch(/name/);
    expect(problem(themeJSON({ name: "  " }))).toMatch(/name/);
    expect(problem(themeJSON({ description: "a\u0007b" }))).toMatch(/description/);
    expect(problem(themeJSON({ ansi: ANSI.slice(0, 8) }))).toMatch(/16/);
    expect(problem(themeJSON({ icon: "../../etc/passwd" }))).toMatch(/icon/);
    expect(problem(themeJSON({ "background-image": "https://evil.example/x.png" }))).toMatch(/background picture/);
    expect(problem(themeJSON({ "background-image-tint": 2 }))).toMatch(/tint/);
    expect(problem(themeJSON({ format: 2 }))).toMatch(/newer/);
  });

  it("knows pictures by their bytes", () => {
    expect(picture(png(640, 400))).toEqual({ ext: "png", width: 640, height: 400 });
    expect(picture(jpeg)).toEqual({ ext: "jpg", width: 600, height: 300 });
    expect(picture(enc.encode("GIF89a........"))).toBeNull();
    expect(picture(png(9000, 10))).toBeNull();
    expect(picture(png(0, 10))).toBeNull();
  });

  it("makes ids of names", () => {
    expect(slug("Quantum Moon 2!")).toBe("quantum-moon-2");
    expect(slug("Café Noir")).toBe("cafe-noir");
    expect(slug("!!!")).toBe("theme");
  });
});

describe("theme files", () => {
  it("reads one, without its format", async () => {
    const f = await readThemeFile(await themeFile(themeJSON({ "background-image": "background.png" }), { "background.png": png(64, 32) }));
    expect(f.json.name).toBe("Hyper Light");
    expect(f.json.format).toBeUndefined();
    expect(f.pictures.map((p) => [p.name, p.width, p.height])).toEqual([["background.png", 64, 32]]);
  });

  it("refuses files its theme doesn't name, false pictures and missing ones", async () => {
    expect(await refused(await themeFile(themeJSON(), { "run.sh": enc.encode("#!/bin/sh") }))).toMatch(/doesn't use/);
    expect(await refused(await themeFile(themeJSON({ "background-image": "background.png" }), { "background.png": jpeg }))).toMatch(/isn't the PNG/);
    expect(await refused(await themeFile(themeJSON({ "background-image": "background.png" })))).toMatch(/missing/);
    expect(await refused(await zip([{ name: "notes.txt", data: enc.encode("{}") }]))).toMatch(/no theme.json/);
  });

  it("refuses folders, hidden or repeated names, encryption and too many files", async () => {
    const t = enc.encode(JSON.stringify(themeJSON()));
    expect(await refused(await zip([{ name: "../theme.json", data: t }]))).toMatch(/besides a theme/);
    expect(await refused(await zip([{ name: "theme.json", data: t }, { name: ".DS_Store", data: t }]))).toMatch(/besides a theme/);
    expect(await refused(await zip([{ name: "theme.json", data: t }, { name: "THEME.json", data: t }]))).toMatch(/besides a theme/);
    expect(await refused(await zip([{ name: "theme.json", data: t, flags: 1 }]))).toMatch(/encrypted/);
    const many = Array.from({ length: 5 }, (_, i) => ({ name: `f${i}`, data: t }));
    expect(await refused(await zip(many))).toMatch(/more files/);
  });

  it("stops a zip bomb at the size it claims, and refuses one that claims too much", async () => {
    const zeros = new Uint8Array(4 * 1024 * 1024);
    // 4 MB of zeros, claiming to be 1 KB: unpacking stops at 1 KB.
    expect(await refused(await zip([{ name: "theme.json", data: zeros, deflate: true, claim: 1024 }]))).toMatch(/bigger than it says|damaged/);
    // Claiming 6 MB: refused before anything is unpacked.
    expect(await refused(await zip([{ name: "theme.json", data: zeros, deflate: true, claim: 6 * 1024 * 1024 }]))).toMatch(/bigger than a theme/);
  });

  it("refuses damaged zips", async () => {
    const good = await themeFile();
    const bad = good.slice();
    bad[40] ^= 0xff;
    expect(await refused(bad)).toMatch(/damaged|theme/);
    expect(await refused(enc.encode("not a zip at all, not even close"))).toMatch(/damaged/);
  });
});
