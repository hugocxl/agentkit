// Check the built site in _site/: links, anchors, assets and the @hugocxl/design page contract.
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import assert from "node:assert/strict";
import { JSDOM } from "jsdom";

const site = "_site";
const pages = ["index.html", "docs.html", "commands.html", "validation.html", "changelog.html"];
const docs = new Map(pages.map((name) => [name, new JSDOM(readFileSync(`${site}/${name}`, "utf8")).window.document]));
const version = readFileSync("../Sources/AgentCore/AgentKitVersion.swift", "utf8").match(/current = "([^"]+)"/)[1];
const local = (href) => !/^(https?:|mailto:|data:)/.test(href);
let links = 0;

// _site/design holds @hugocxl/design's stylesheet and scripts byte for byte, and nothing else:
// no fonts, sounds or old system/ folder.
const design = join(dirname(createRequire(import.meta.url).resolve("@hugocxl/design/package.json")), "dist");
const designFiles = ["design.css", "design.js", "theme.js"];
assert.deepEqual(readdirSync(`${site}/design`).sort(), designFiles, "design: files");
for (const file of designFiles) {
  assert.ok(readFileSync(join(design, file)).equals(readFileSync(`${site}/design/${file}`)), `design/${file} differs from @hugocxl/design`);
}
assert.ok(!existsSync(`${site}/system`), "no system/ folder from @hugocxl/design-system");
const assets = readdirSync(site, { recursive: true }).map(String).filter((path) => statSync(join(site, path)).isFile());
assert.deepEqual(assets.filter((path) => /\.(woff2?|ttf|otf|mp3|wav|ogg)$/.test(path)), [], "no fonts or sounds");

// Inline artwork matches the packages: same viewBox and drawing as the Stroke icon or vector of that name.
const parse = (markup) => JSDOM.fragment(markup.trim()).firstElementChild;
const artwork = async (specifier) => parse(String(Object.values(await import(specifier))[0]));
const packaged = new Map();
const original = (svg) => {
  const key = svg.matches(".ds-icon") ? `@hugocxl/icons/js/stroke/${svg.dataset.icon}` : `@hugocxl/vectors/js/${svg.dataset.vector}`;
  if (!packaged.has(key)) packaged.set(key, artwork(key).catch(() => null));
  return packaged.get(key);
};
const drawing = (svg) => svg.innerHTML.replace(/\s*\n\s*/g, "");

for (const [name, doc] of docs) {
  for (const a of doc.querySelectorAll("a[href]")) {
    const href = a.getAttribute("href");
    if (!local(href)) continue;
    links++;
    const [path, hash] = href.split("#");
    const target = !path || path === "./" ? (path ? "index.html" : name) : path;
    assert.ok(existsSync(`${site}/${target}`), `${name}: missing ${href}`);
    if (hash) assert.ok(docs.get(target)?.getElementById(hash), `${name}: missing anchor ${href}`);
  }
  for (const element of doc.querySelectorAll("[src], link[href]")) {
    const path = (element.getAttribute("src") || element.getAttribute("href")).split(/[?#]/)[0];
    if (local(path)) assert.ok(existsSync(`${site}/${path}`), `${name}: missing asset ${path}`);
  }
}

// Every page is a @hugocxl/design page in the plain layout with the shared masthead and footer.
const linkList = (root) => [...root.querySelectorAll("a")].map((a) => `${a.textContent.trim()} ${a.getAttribute("href")}`);
const glyphs = /[←-⇿⌀-⏿■-➿⤀-⥿⬀-⯿\u{1f300}-\u{1faff}]/u;
for (const name of pages) {
  const doc = docs.get(name);
  const body = doc.body;
  assert.ok(body.classList.contains("ds"), `${name}: body.ds`);
  assert.equal(body.dataset.layout, "plain", `${name}: plain layout only`);
  assert.equal(doc.querySelectorAll('[data-layout="field"], .ds-field').length, 0, `${name}: no field`);
  assert.ok(doc.querySelector('head link[rel=stylesheet][href="design/design.css"]'), `${name}: design.css`);
  assert.ok(doc.querySelector('head script[src="design/theme.js"]:not([type])'), `${name}: theme.js`);
  assert.ok(doc.querySelector('head script[type=module][src="design/design.js"]'), `${name}: design.js`);
  assert.equal(body.firstElementChild.className, "ds-masthead", `${name}: masthead first`);
  assert.equal(body.lastElementChild.className, "ds-footer", `${name}: footer last`);
  assert.deepEqual(linkList(doc.querySelector(".ds-masthead")), [
    "AgentKit ./",
    "Docs docs.html",
    "Changelog changelog.html",
    "GitHub https://github.com/hugocxl/agentkit",
  ]);
  // The bar: wordmark, a nav of at most three items each led by an icon, one page link, the theme button.
  const masthead = doc.querySelector(".ds-masthead");
  assert.deepEqual([...masthead.children].map((el) => el.tagName + (el.className ? `.${el.className}` : "")), ["A.ds-wordmark", "NAV", "A", "BUTTON.ds-theme"], `${name}: masthead parts`);
  const navItems = masthead.querySelectorAll(':scope > nav[aria-label="Main"] > a');
  assert.ok(navItems.length <= 3, `${name}: at most three nav items`);
  for (const a of navItems) assert.ok(a.firstElementChild?.matches("svg.ds-icon[data-icon]"), `${name}: nav item ${a.textContent.trim()} icon`);
  assert.deepEqual([...navItems].map((a) => a.firstElementChild.dataset.icon), ["book-open", "calendar"], `${name}: nav icons`);
  const current = [...masthead.querySelectorAll('[aria-current="page"]')].map((a) => a.getAttribute("href"));
  assert.deepEqual(current, [...navItems].some((a) => a.getAttribute("href") === name) ? [name] : [], `${name}: current nav item`);
  assert.ok(masthead.querySelector(':scope > button.ds-theme[data-ds-theme][aria-label] > svg.ds-icon[data-icon="contrast"]'), `${name}: theme button`);
  // Nothing @hugocxl/design removed: sounds, menus, pagers, forms, notes, dots, second bars.
  assert.equal(doc.querySelectorAll(".ds-sound, [data-ds-sound], .ds-menu, .ds-pager, .ds-form, .ds-input, .ds-note, .ds-dot, .ds-subnav, .ds-statement").length, 0, `${name}: removed classes`);
  assert.ok(!doc.querySelector('script[src*="sounds"]'), `${name}: no sounds script`);
  assert.deepEqual(linkList(doc.querySelector(".ds-footer")), [
    "GitHub https://github.com/hugocxl",
    "npm https://www.npmjs.com/~hugocxl",
  ]);
  assert.equal(doc.querySelector(".ds-footer > ul:first-child").textContent.trim(), "© 2026 Hugo Corta", `${name}: footer credit`);
  assert.ok(doc.querySelectorAll(".ds-accent").length <= 2, `${name}: accent budget`);
  assert.ok(doc.querySelectorAll(".ds-button").length <= 1, `${name}: one filled button`);
  assert.equal(doc.querySelectorAll("main article.ds-column.ds-opening").length, 1, `${name}: one column`);
  assert.doesNotMatch(body.textContent, glyphs, `${name}: symbol character used as an icon`);
  for (const svg of doc.querySelectorAll("svg")) {
    assert.ok(svg.matches(".ds-icon[data-icon][aria-hidden=true], .ds-vector[data-vector][role=img]"), `${name}: svg outside the icon and vector sets`);
    assert.ok(!svg.closest(".ds-accent"), `${name}: artwork in accent`);
    assert.ok(!svg.hasAttribute("xmlns") && !svg.hasAttribute("color"), `${name}: vector attributes`);
    if (svg.matches(".ds-vector")) assert.ok(svg.querySelector("title")?.textContent.trim(), `${name}: vector title`);
  }
  for (const svg of doc.querySelectorAll(".ds-icon, .ds-vector")) {
    const label = svg.dataset.icon ?? svg.dataset.vector;
    const source = await original(svg);
    assert.ok(source, `${name}: ${label} is not in the package`);
    assert.equal(svg.getAttribute("viewBox"), source.getAttribute("viewBox"), `${name}: ${label} viewBox`);
    assert.equal(drawing(svg), drawing(source), `${name}: ${label} differs from the package`);
  }
  for (const img of doc.querySelectorAll("img")) assert.ok(img.getAttribute("alt"), `${name}: img alt`);
  for (const table of doc.querySelectorAll("table")) {
    assert.ok(table.classList.contains("ds-table") && table.parentElement.matches(".ds-table-scroll[tabindex]"), `${name}: table wrapper`);
  }
  for (const pre of doc.querySelectorAll("pre")) {
    assert.ok(pre.matches(".ds-code > pre[tabindex] + button") || pre.parentElement.matches(".ds-code"), `${name}: code block`);
  }
}

// Recipe order, read from the article's children.
const kind = (el) =>
  el.matches(".ds-hero") ? "hero"
  : el.matches(".ds-title") ? "title"
  : el.matches(".ds-meta") ? "meta"
  : el.matches(".ds-section") ? "section"
  : el.matches("figure.ds-wide") ? "figure-wide"
  : el.matches("ul.ds-grid.ds-wide") ? "figure-grid"
  : el.matches(".ds-index") ? "index"
  : el.matches(".ds-button") ? "button"
  : `?${el.tagName}`;
const sequence = (name) => [...docs.get(name).querySelector("main article").children].map(kind).join(" ");

// home: masthead hero (figure-wide | figure-grid) (section | figure-wide | figure-grid)* footer
const home = docs.get("index.html");
assert.match(sequence("index.html"), /^hero (figure-wide|figure-grid)( section| figure-wide| figure-grid)*$/, `home order: ${sequence("index.html")}`);
const hero = home.querySelector(".ds-hero");
assert.deepEqual([...hero.children].map((el) => el.tagName + (el.className ? `.${el.className}` : "")), ["P.ds-eyebrow", "H1", "P", "P.ds-actions"], "hero parts");
assert.equal(hero.querySelector(".ds-eyebrow").textContent.trim(), "AgentKit", "hero eyebrow");
assert.ok(hero.querySelector("h1 > .ds-accent:last-child"), "hero accent phrase ends the headline");
assert.ok(hero.querySelector('.ds-actions > a.ds-more > svg.ds-icon[data-icon="arrow-right"]:last-child'), "hero secondary button");
assert.match(hero.querySelector(".ds-more").textContent, new RegExp(`Version ${version.replaceAll(".", "\\.")}`));
assert.equal(home.querySelectorAll(".ds-accent").length, 1);
// Pictures are scarce: the screen under the hero, then a close-up only beside the words of the
// section it illustrates. Each has a file per theme, shown by data-theme-only, and only the
// hero's light one loads with the page.
const pictures = [...home.querySelectorAll(".ds-media:has(img)")];
assert.ok(pictures.length <= 3, "pictures are scarce");
assert.ok(pictures[0]?.matches(".ds-hero + figure.ds-wide > .ds-media"), "the screen follows the hero");
for (const media of pictures) {
  assert.ok(media.matches("figure.ds-wide > .ds-media, .ds-section.ds-wide:has(> h2 + p) > figure:last-child > .ds-media"), "picture under the hero or beside its words");
  const [light, dark] = media.children;
  assert.deepEqual([...media.children].map((img) => img.dataset.themeOnly), ["light", "dark"], "picture per theme");
  assert.equal(light.alt, dark.alt, "one description per picture");
  assert.equal(dark.getAttribute("loading"), "lazy", "the dark picture waits");
  assert.ok(media === pictures[0] ? light.getAttribute("fetchpriority") === "high" : light.getAttribute("loading") === "lazy", "only the hero loads with the page");
  for (const img of media.children) {
    assert.ok(img.getAttribute("width") && img.getAttribute("height") && img.getAttribute("sizes"), "picture size");
    for (const file of img.getAttribute("srcset").split(", ")) assert.ok(assets.includes(file.split(" ")[0]), `picture file ${file}`);
  }
}
const grid = home.querySelector(".ds-grid");
assert.equal(grid.children.length, Number(grid.dataset.columns), "grid columns");
assert.equal(home.querySelector(".ds-button").getAttribute("href"), "docs.html");

// docs: masthead title meta? section (section | figure-wide)* footer
const docsPage = docs.get("docs.html");
assert.match(sequence("docs.html"), /^title( meta)? section( section| figure-wide)*$/, `docs order: ${sequence("docs.html")}`);
assert.equal(docsPage.querySelectorAll(".ds-accent").length, 0);
assert.ok(docsPage.querySelectorAll(".ds-section > h2").length >= 10, "docs sections");
assert.ok(docsPage.querySelectorAll(".ds-code > pre[tabindex] + button").length >= 6, "docs code blocks");
for (const id of ["install", "build-an-ai-first-app", "connect-your-app", "own-the-lifecycle", "serve-multiple-projects"]) {
  assert.ok(docsPage.getElementById(id), `docs: #${id}`);
}
assert.match(docsPage.body.textContent, new RegExp(`from: "${version.replaceAll(".", "\\.")}"`), "docs install version");
assert.ok(docsPage.getElementById("choose-providers"), "docs: #choose-providers");

// commands, validation: masthead title meta? section+ footer; changelog: title meta? section index
assert.match(sequence("changelog.html"), /^title( meta)? section index$/, `changelog order: ${sequence("changelog.html")}`);
assert.equal(docs.get("changelog.html").querySelectorAll(".ds-accent").length, 0, "changelog: no accent");
for (const name of ["commands.html", "validation.html"]) {
  assert.match(sequence(name), /^title( meta)? section( section)*$/, `${name} order: ${sequence(name)}`);
  assert.equal(docs.get(name).querySelectorAll(".ds-accent").length, 0, `${name}: no accent`);
}
assert.ok(docs.get("commands.html").querySelectorAll(".ds-section > h2").length >= 4, "commands sections");
// The changelog starts with the package's version, and every release has its own anchor.
const releases = [...docs.get("changelog.html").querySelectorAll(".ds-index > li[id]")];
assert.equal(releases[0]?.id, `v${version.replaceAll(".", "-")}`, "changelog starts with the current version");
assert.equal(releases.length, (readFileSync("../CHANGELOG.md", "utf8").match(/^## /gm) ?? []).length, "changelog releases");
// Docs links to the other Markdown files stay on the site.
for (const a of docsPage.querySelectorAll("a[href]")) {
  assert.doesNotMatch(a.getAttribute("href"), /\/(commands|VALIDATION|CHANGELOG)\.md/, `docs: ${a.getAttribute("href")} should link to its page`);
}

// Site CSS stays inside the design system's tokens.
const css = readFileSync("site.css", "utf8").replace(/\/\*[\s\S]*?\*\//g, "");
assert.doesNotMatch(css, /#[0-9a-f]{3,8}\b|rgba?\(|hsla?\(|oklch\(/i, "site.css: literal color");
assert.doesNotMatch(css, /box-shadow|text-shadow|gradient|font-family|font-weight|border-radius:\s*\d/i, "site.css: off-token style");
// Code takes the design's --ds-mono from design.css; site.css sets no face of its own.
assert.doesNotMatch(css, /menlo|courier|consolas/i, "site.css: monospace face");
for (const [name, doc] of docs) {
  for (const el of doc.querySelectorAll("[style]")) assert.doesNotMatch(el.getAttribute("style"), /mono|font-family/i, `${name}: inline font`);
}
for (const [, property] of css.matchAll(/var\((--[\w-]+)/g)) assert.match(property, /^--ds-/, `site.css: ${property}`);

// ─── Search engines and assistants ──────────────────────────────────────
const origin = "https://hugocxl.github.io/agentkit/";
const exists = (url) => url.startsWith(origin) && existsSync(`${site}/${url.slice(origin.length) || "index.html"}`);
const seen = { titles: new Set(), descriptions: new Set() };
const sitemap = readFileSync(`${site}/sitemap.xml`, "utf8");
const content = (doc, selector) => doc.querySelector(selector)?.getAttribute("content") ?? "";
for (const name of pages) {
  const doc = docs.get(name);
  const url = origin + (name === "index.html" ? "" : name);
  const title = doc.title;
  const description = content(doc, 'meta[name="description"]');
  assert.ok(title.length >= 30 && title.length <= 65, `${name}: title is ${title.length} characters`);
  assert.ok(description.length >= 110 && description.length <= 160, `${name}: description is ${description.length} characters`);
  assert.ok(!seen.titles.has(title) && !seen.descriptions.has(description), `${name}: title and description are its own`);
  seen.titles.add(title);
  seen.descriptions.add(description);
  assert.equal(doc.documentElement.lang, "en", `${name}: lang`);
  assert.equal(doc.querySelectorAll("h1").length, 1, `${name}: one h1`);
  // Headings never skip a level: tiles and index entries that follow the h1 directly are h2, and h3 only sits under an h2.
  let level = 0;
  for (const heading of doc.querySelectorAll("h1, h2, h3, h4, h5, h6")) {
    const next = Number(heading.tagName[1]);
    assert.ok(next <= level + 1, `${name}: ${heading.tagName.toLowerCase()} "${heading.textContent.trim()}" follows an h${level}`);
    level = next;
  }
  assert.ok(!doc.querySelector('meta[name="robots"]'), `${name}: indexable`);
  assert.equal(doc.querySelector('link[rel="canonical"]').href, url, `${name}: canonical`);
  assert.equal(content(doc, 'meta[property="og:url"]'), url, `${name}: og:url`);
  assert.equal(content(doc, 'meta[property="og:title"]'), title, `${name}: og:title`);
  assert.equal(content(doc, 'meta[property="og:description"]'), description, `${name}: og:description`);
  for (const property of ["og:type", "og:site_name", "og:locale", "og:image:width", "og:image:height", "og:image:alt"]) {
    assert.ok(content(doc, `meta[property="${property}"]`), `${name}: ${property}`);
  }
  assert.equal(content(doc, 'meta[name="twitter:card"]'), "summary_large_image", `${name}: twitter:card`);
  for (const image of [content(doc, 'meta[property="og:image"]'), content(doc, 'meta[name="twitter:image"]')]) {
    assert.ok(exists(image), `${name}: social image ${image}`);
  }
  // The social image is the size its tags say: a PNG keeps width and height at bytes 16 and 20.
  const png = readFileSync(`${site}/${content(doc, 'meta[property="og:image"]').slice(origin.length)}`);
  assert.equal(`${png.readUInt32BE(16)}x${png.readUInt32BE(20)}`, `${content(doc, 'meta[property="og:image:width"]')}x${content(doc, 'meta[property="og:image:height"]')}`, `${name}: social image size`);
  assert.ok(sitemap.includes(`<loc>${url}</loc>`), `${name}: in sitemap.xml`);

  // Structured data parses, names this page, and only points at pages that exist.
  const blocks = [...doc.querySelectorAll('script[type="application/ld+json"]')];
  assert.equal(blocks.length, 1, `${name}: one JSON-LD block`);
  const graph = JSON.parse(blocks[0].textContent)["@graph"];
  const types = graph.map((node) => node["@type"]);
  if (name === "index.html") assert.deepEqual(types, ["WebSite", "Person", "SoftwareSourceCode"], "home structured data");
  else {
    assert.ok(["TechArticle", "WebPage"].includes(types[0]) && types[1] === "BreadcrumbList", `${name}: structured data ${types}`);
    assert.equal(graph[0].url, url, `${name}: structured data url`);
    const trail = graph[1].itemListElement;
    assert.deepEqual(trail.map((item) => item.position), trail.map((_, index) => index + 1), `${name}: breadcrumb positions`);
    assert.equal(trail.at(-1).item, url, `${name}: breadcrumb ends here`);
    for (const item of trail) assert.ok(exists(item.item), `${name}: breadcrumb ${item.item}`);
  }
  const software = graph.find((node) => node["@type"] === "SoftwareSourceCode") ?? graph[0].about;
  assert.equal(software.version, version, `${name}: structured data version`);
  for (const time of doc.querySelectorAll("time")) assert.match(time.getAttribute("datetime") ?? "", /^\d{4}-\d{2}-\d{2}$/, `${name}: time datetime`);
}
assert.equal((sitemap.match(/<url>/g) ?? []).length, pages.length, "sitemap.xml lists the indexable pages and nothing else");
assert.equal((sitemap.match(/<lastmod>\d{4}-\d{2}-\d{2}<\/lastmod>/g) ?? []).length, pages.length, "sitemap.xml lastmod");
JSON.parse(readFileSync(`${site}/site.webmanifest`, "utf8")).icons.forEach((icon) => assert.ok(existsSync(`${site}/${icon.src}`), `manifest: ${icon.src}`));

// The 404 page is kept out of search and works from any depth.
const missing = new JSDOM(readFileSync(`${site}/404.html`, "utf8")).window.document;
assert.equal(content(missing, 'meta[name="robots"]'), "noindex", "404: noindex");
assert.equal(missing.querySelector("base")?.getAttribute("href"), "/agentkit/", "404: base");
assert.ok(!missing.querySelector('link[rel="canonical"]') && !sitemap.includes("404"), "404: not canonical, not in the sitemap");
for (const a of missing.querySelectorAll("a[href]")) {
  const href = a.getAttribute("href");
  if (local(href)) assert.ok(existsSync(`${site}/${href === "./" ? "index.html" : href}`), `404: missing ${href}`);
}

// llms.txt follows llmstxt.org: a name, a summary in a blockquote, then sections of links that all resolve.
const llms = readFileSync(`${site}/llms.txt`, "utf8");
assert.match(llms, /^# AgentKit\n\n> .+\n/, "llms.txt: name and summary");
assert.ok(llms.includes(version), "llms.txt: version");
const llmsLinks = [...llms.matchAll(/^- \[[^\]]+\]\(([^)]+)\): .+$/gm)].map((match) => match[1]);
assert.ok(llmsLinks.length >= 6, "llms.txt: links");
for (const link of llmsLinks) if (link.startsWith(origin)) assert.ok(exists(link), `llms.txt: missing ${link}`);
// Each Markdown page is served beside its HTML, with no link left relative to the repository.
const full = readFileSync(`${site}/llms-full.txt`, "utf8");
for (const name of pages.filter((page) => page !== "index.html")) {
  const markdown = readFileSync(`${site}/${name}.md`, "utf8");
  assert.ok(llmsLinks.includes(`${origin}${name}.md`), `llms.txt: ${name}.md`);
  assert.equal(docs.get(name).querySelector('link[rel="alternate"][type="text/markdown"]')?.getAttribute("href"), `${name}.md`, `${name}: Markdown alternate`);
  for (const [, href] of markdown.matchAll(/\]\(([^)\s]+)\)/g)) {
    assert.match(href, /^(https?:|mailto:|#)/, `${name}.md: relative link ${href}`);
    if (href.startsWith(origin)) assert.ok(exists(href.split("#")[0]), `${name}.md: missing ${href}`);
  }
  assert.ok(full.includes(markdown.trim()), `llms-full.txt: ${name}.md`);
}
assert.ok(full.includes(home.querySelector(".ds-hero > p:not([class])").textContent.trim()), "llms-full.txt: home page");

console.log(`Site verified: ${pages.length} pages, ${links} local links.`);
