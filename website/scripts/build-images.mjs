// Draw the touch icons and social image into assets/, which is committed. (The favicon is an SVG the site's build writes.)
// Run by hand (npm run build:images) when the artwork or the home page's headline changes: it needs
// Google Chrome to turn pages into PNG files, which the site's own build and CI do not have.
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { pathToFileURL } from "node:url";

const chrome = process.env.CHROME ?? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const design = join(dirname(createRequire(import.meta.url).resolve("@hugocxl/design/package.json")), "dist");
const svg = async (specifier) => String(Object.values(await import(specifier))[0]).trim();
// Both are drawn in the design's dark theme, with its own canvas and ink.
const dark = readFileSync(join(design, "design.css"), "utf8").match(/\[data-theme=dark\]\s*\{[^}]*\}/)?.[0] ?? "";
const [canvas, ink] = ["canvas", "ink"].map((name) => dark.match(new RegExp(`--ds-${name}:\\s*(#[0-9a-f]{3,8})`, "i"))?.[1]);
if (!canvas || !ink) throw new Error("@hugocxl/design: no dark canvas and ink");

// The mark is the Stroke message-circle icon from @hugocxl/icons, in ink on the canvas.
const glyph = (await svg("@hugocxl/icons/js/stroke/message-circle")).replace(/^<svg[^>]*>|<\/svg>$/g, "").replace(/\s*\n\s*/g, "");
// The tile is square because the system masks touch icons itself.
const mark = () =>
  `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" fill="${canvas}"/><g transform="translate(6 6) scale(1.25)" color="${ink}">${glyph}</g></svg>\n`;

// The social image repeats the home page's hero and first figure, in the design system's own type.
const hero = readFileSync("index.html", "utf8").match(/<h1>([\s\S]*?)<\/h1>\s*<p>([\s\S]*?)<\/p>/);
if (!hero) throw new Error("index.html: no hero headline");
const figure = (await svg("@hugocxl/vectors/js/ai-assistant")).replace(/\s+color="[^"]*"/, "");
const card = `<!doctype html>
<html lang="en" data-theme="dark">
<meta charset="utf-8">
<link rel="stylesheet" href="${pathToFileURL(join(design, "design.css"))}">
<style>
  html, body { width: 1200px; height: 630px; margin: 0; overflow: hidden }
  #card { display: grid; grid-template-columns: 1fr 360px; align-items: center; gap: 0 56px; width: 1200px; height: 630px; padding: 0 80px; box-sizing: border-box }
  #card h1 { font-size: 72px; line-height: 1.05; letter-spacing: -.035em; font-weight: 500; text-wrap: balance }
  #card p { margin-top: 32px; font-size: 27px; line-height: 1.4; color: var(--ds-muted); text-wrap: pretty }
  #card .ds-eyebrow { margin: 0 0 32px; font-size: 22px }
  #card svg { width: 360px; height: 270px; color: var(--ds-muted) }
</style>
<body class="ds">
  <div id="card"><div><p class="ds-eyebrow">AgentKit</p><h1>${hero[1]}</h1><p>${hero[2]}</p></div>${figure}</div>
</body>
</html>`;

const work = mkdtempSync(join(tmpdir(), "agentkit-images-"));
const shoot = (name, markup, width, height) => {
  const page = join(work, `${name}.html`);
  writeFileSync(page, markup);
  execFileSync(chrome, [
    "--headless=new", "--disable-gpu", "--hide-scrollbars", "--force-device-scale-factor=1",
    `--window-size=${width},${height}`, `--screenshot=${join("assets", name)}`, pathToFileURL(page).href,
  ], { stdio: "ignore" });
};
const tile = (size) => `<!doctype html><style>html, body { margin: 0; background: ${canvas} } svg { display: block; width: ${size}px; height: ${size}px }</style>${mark()}`;

mkdirSync("assets", { recursive: true });
shoot("og.png", card, 1200, 630);
shoot("apple-touch-icon.png", tile(180), 180, 180);
shoot("icon-192.png", tile(192), 192, 192);
shoot("icon-512.png", tile(512), 512, 512);
rmSync(work, { recursive: true, force: true });
console.log("Drew assets/: og.png, apple-touch-icon.png, icon-192.png, icon-512.png.");
