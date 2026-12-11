// Build the GitHub Pages site from website/ into _site/.
// Pages follow @hugocxl/design, with icons from @hugocxl/icons and figures from @hugocxl/vectors (npm dev dependencies).
// The docs, commands and validation pages are their Markdown files rendered into sections; the changelog is an index.
// Search engines and assistants get the same facts from the same sources: canonical, Open Graph and JSON-LD
// in every head, sitemap.xml, llms.txt, llms-full.txt and each Markdown page beside its HTML as <page>.md.
import { cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { JSDOM } from "jsdom";
import { marked } from "marked";

const out = "_site";
const site = "https://hugocxl.github.io/agentkit/";
const repository = "https://github.com/hugocxl/agentkit";
const read = (path) => readFileSync(path, "utf8");
const escape = (text) =>
  String(text).replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]);

// ─── Facts from the package ─────────────────────────────────────────────
const version = read("../Sources/AgentCore/AgentKitVersion.swift").match(/current = "([^"]+)"/)?.[1];
if (!version) throw new Error("No version in AgentKitVersion.swift");
const release = read("../CHANGELOG.md").match(/^## (\S+) - (\d{4}-\d{2}-\d{2})$/m);
if (!release || release[1] !== version) throw new Error(`CHANGELOG.md does not start with ${version}`);
const date = new Date(`${release[2]}T00:00:00Z`);
const facts = {
  version,
  "release-datetime": release[2],
  "release-date": date.toLocaleDateString("en-GB", { day: "numeric", month: "long", year: "numeric", timeZone: "UTC" }),
};

// ─── Artwork: Stroke icons from @hugocxl/icons, figures from @hugocxl/vectors ─
// The stylesheet and scripts the site serves from @hugocxl/design, copied into _site/design/.
const design = join(dirname(createRequire(import.meta.url).resolve("@hugocxl/design/package.json")), "dist");
const designFiles = ["design.css", "theme.js", "design.js"];
const svg = async (specifier) => String(Object.values(await import(specifier))[0]);
const icon = async (name) =>
  (await svg(`@hugocxl/icons/js/stroke/${name}`))
    .trim()
    .replace(/^<svg[^>]*>/, `<svg class="ds-icon" data-icon="${name}" viewBox="0 0 16 16" fill="none" aria-hidden="true">`)
    .replace(/\s*\n\s*/g, "");
const vector = async (name) =>
  (await svg(`@hugocxl/vectors/js/${name}`))
    .trim()
    .replace(/^<svg([^>]*)>/, (_, attributes) =>
      `<svg class="ds-vector" data-vector="${name}"${attributes.replace(/\s+xmlns="[^"]*"/, "").replace(/\s+color="[^"]*"/, "")}>`,
    )
    .replace(/\s*\n\s*/g, "");

// ─── Docs: Markdown files rendered into sections ────────────────────────
const slug = (text) => text.toLowerCase().replace(/[^\w\s-]/g, "").trim().replace(/\s+/g, "-");
const github = `${repository}/blob/main/`;
// Markdown files with a page of their own; links to them stay on the site.
const pages = {
  "content/INTEGRATION.md": "docs.html",
  "content/commands.md": "commands.html",
  "content/VALIDATION.md": "validation.html",
  "../CHANGELOG.md": "changelog.html",
};
// A link from a file in docs/: `../X.md` is at the root, `X.md` beside it.
const pageFor = (href) => (href.startsWith("../") ? pages[href] : pages[`content/${href}`]);
const renderer = new marked.Renderer();
renderer.code = ({ text }) =>
  `<div class="ds-code"><pre tabindex="0"><code>${escape(text)}</code></pre><button type="button">Copy</button></div>\n`;
const baseTable = renderer.table.bind(renderer);
renderer.table = (token) =>
  `<div class="ds-table-scroll" tabindex="0">${baseTable(token).replace("<table>", '<table class="ds-table">')}</div>\n`;
const baseTableHeader = renderer.tablecell.bind(renderer);
renderer.tablecell = (token) => baseTableHeader(token).replace(/^<th>/, '<th scope="col">');
renderer.link = function ({ href, title, tokens }) {
  const [path, hash] = href.split("#");
  const target = href.startsWith("https://hugocxl.github.io/agentkit/docs.html")
    ? "docs.html"
    : pageFor(path) ? pageFor(path) + (hash ? `#${hash}` : "")
    : href.replace(/^\.\.\/(.+)$/, `${github}$1`).replace(/^([\w-]+\.md)$/, `${github}website/content/$1`);
  return `<a href="${escape(target)}"${title ? ` title="${escape(title)}"` : ""}>${this.parser.parseInline(tokens)}</a>`;
};

// One page's sections: each ## heading opens one. `subheadings` allows ### inside them,
// and `id` names a section from its heading text.
function renderMarkdown(path, { subheadings = false, id = slug } = {}) {
  const tokens = marked.lexer(read(path));
  let title = "Docs";
  const groups = [{ id: null, heading: null, tokens: [] }];
  for (const token of tokens) {
    if (token.type === "heading" && token.depth === 1) title = token.text;
    else if (token.type === "heading" && token.depth === 2) groups.push({ id: id(token.text), heading: token, tokens: [] });
    else if (token.type === "heading" && !(subheadings && token.depth === 3)) throw new Error(`${path}: use only # and ## headings (${token.raw.trim()})`);
    else groups.at(-1).tokens.push(token);
  }
  // The lead paragraph drops the sentence pointing readers of the Markdown file to this site.
  const lead = groups[0].tokens.find((token) => token.type === "paragraph");
  if (lead) lead.tokens = marked.lexer(lead.text.replace(/\s*This guide is also published at .*$/, ""))[0].tokens;
  const html = groups
    .filter((group) => group.heading || group.tokens.some((token) => token.type !== "space"))
    .map((group) => {
      const body = marked.parser(Object.assign(group.tokens, { links: tokens.links }), { renderer });
      const heading = group.heading ? `        <h2>${marked.parseInline(group.heading.text)}</h2>\n` : "";
      return `      <section class="ds-section"${group.id ? ` id="${group.id}"` : ""}>\n${heading}${body}      </section>`;
    })
    .join("\n");
  return { title, html };
}

const integration = renderMarkdown("content/INTEGRATION.md");
const commands = renderMarkdown("content/commands.md");
const validation = renderMarkdown("content/VALIDATION.md");
// Each release is a row of the index named for its version, such as #v1-5-0, with one
// paragraph per group: <strong>Added.</strong> and its entries. The version is an h2: the index follows the
// page's h1 with no h2 between.
const releases = [];
for (const line of read("../CHANGELOG.md").split("\n")) {
  const heading = line.match(/^## (\S+) - (\d{4}-\d{2}-\d{2})$/);
  const group = line.match(/^### (\w+)$/);
  if (heading) releases.push({ version: heading[1], date: heading[2], groups: [] });
  else if (group) releases.at(-1).groups.push({ name: group[1], entries: [] });
  else if (line.startsWith("- ")) releases.at(-1).groups.at(-1).entries.push(line.slice(2));
  else if (line.trim() && !line.startsWith("# ")) throw new Error(`CHANGELOG.md: unexpected line ${line}`);
}
const day = (iso) =>
  new Date(`${iso}T00:00:00Z`).toLocaleDateString("en-GB", { day: "numeric", month: "short", year: "numeric", timeZone: "UTC" });
const changelog = [
  '      <ol class="ds-index">',
  ...releases.map(
    ({ version, date, groups }) =>
      `        <li id="v${version.replaceAll(".", "-")}"><span class="ds-label"><time datetime="${date}">${day(date)}</time></span><div><h2>${escape(version)}</h2>${groups
        .map((group) => `<p><strong>${escape(group.name)}.</strong> ${group.entries.map((entry) => marked.parseInline(entry)).join(" ")}</p>`)
        .join("")}</div></li>`,
  ),
  "      </ol>",
].join("\n");

// ─── Search engines and assistants ──────────────────────────────────────
// Each page's title, description and file name, read from its {{head}} line so nothing is written twice.
const attributesOf = (args) => Object.fromEntries([...args.matchAll(/(\w+)="([^"]*)"/g)].map((m) => [m[1], m[2]]));
const sources = Object.fromEntries(Object.entries(pages).map(([source, page]) => [page, source]));
// label: the page's name in a breadcrumb. parent: the page that links to it. type: what schema.org calls it.
const kinds = {
  "index.html": { label: "AgentKit" },
  "docs.html": { label: "Docs", type: "TechArticle" },
  "commands.html": { label: "Commands", type: "TechArticle", parent: "docs.html" },
  "validation.html": { label: "Validation", type: "TechArticle", parent: "docs.html" },
  "changelog.html": { label: "Changelog", type: "WebPage" },
};
const indexed = Object.keys(kinds);
const meta = Object.fromEntries(
  [...indexed, "404.html"].map((page) => [page, attributesOf(read(page).match(/\{\{head ([^}]*)\}\}/)[1])]),
);
const urlOf = (page) => site + meta[page].canonical;
const markdownOf = (page) => `${page}.md`;
// The platform line is repeated in structured data and llms.txt, so the docs must still say it.
const requirements = marked
  .lexer(read("content/INTEGRATION.md").match(/^## Requirements\n([\s\S]*?)\n## /m)?.[1] ?? "")
  .find((token) => token.type === "paragraph")?.text;
const platform = "macOS 14 or later on Apple silicon";
if (!requirements?.includes(platform)) throw new Error(`INTEGRATION.md: Requirements no longer says ${platform}`);
if (!/^MIT License/.test(read("../LICENSE"))) throw new Error("LICENSE is no longer MIT");
// The page colors of @hugocxl/design, for the browser's own chrome, the manifest and the favicon:
// the first --ds-canvas and --ds-ink are the default theme, the ones under [data-theme=dark] the dark one.
const tokens = read(join(design, "design.css"));
const token = (name, css = tokens) => css.match(new RegExp(`--ds-${name}:\\s*(#[0-9a-f]{3,8})`, "i"))?.[1];
const darkTokens = tokens.match(/\[data-theme=dark\]\s*\{[^}]*\}/)?.[0] ?? tokens;
const colors = {
  light: { canvas: token("canvas"), ink: token("ink") },
  dark: { canvas: token("canvas", darkTokens), ink: token("ink", darkTokens) },
};
for (const [theme, { canvas, ink }] of Object.entries(colors)) if (!canvas || !ink) throw new Error(`@hugocxl/design: no ${theme} canvas and ink`);
const themeColor = [
  `  <meta name="theme-color" media="(prefers-color-scheme: light)" content="${colors.light.canvas}">`,
  `  <meta name="theme-color" media="(prefers-color-scheme: dark)" content="${colors.dark.canvas}">`,
].join("\n");
// The favicon is the Stroke message-circle icon in ink on a tile of the canvas, in the visitor's theme.
const favicon = async () => {
  const glyph = (await svg("@hugocxl/icons/js/stroke/message-circle")).trim().replace(/^<svg[^>]*>|<\/svg>$/g, "").replace(/\s*\n\s*/g, "");
  const style = `rect{fill:${colors.light.canvas}}g{color:${colors.light.ink}}@media (prefers-color-scheme:dark){rect{fill:${colors.dark.canvas}}g{color:${colors.dark.ink}}}`;
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><style>${style}</style><rect width="32" height="32" rx="7"/><g transform="translate(6 6) scale(1.25)">${glyph}</g></svg>\n`;
};
const social = { path: "assets/og.png", width: 1200, height: 630, alt: "AgentKit: a native AI conversation, inside your Mac app." };

const ids = { person: "https://hugocxl.com/#person", website: `${site}#website`, code: `${site}#package` };
const person = {
  "@type": "Person",
  "@id": ids.person,
  name: "Hugo Corta",
  url: "https://hugocxl.com",
  sameAs: ["https://github.com/hugocxl", "https://www.npmjs.com/~hugocxl"],
};
const image = { "@type": "ImageObject", url: site + social.path, width: social.width, height: social.height };
const breadcrumb = (page) => {
  const trail = [];
  for (let at = page; at; at = kinds[at].parent ?? (at === "index.html" ? null : "index.html")) trail.unshift(at);
  return {
    "@type": "BreadcrumbList",
    itemListElement: trail.map((at, index) => ({ "@type": "ListItem", position: index + 1, name: kinds[at].label, item: urlOf(at) })),
  };
};
function structuredData(page) {
  const { title, description } = meta[page];
  if (page === "index.html") {
    return [
      { "@type": "WebSite", "@id": ids.website, url: site, name: "AgentKit", description, inLanguage: "en", author: { "@id": ids.person }, publisher: { "@id": ids.person } },
      person,
      {
        "@type": "SoftwareSourceCode",
        "@id": ids.code,
        name: "AgentKit",
        description,
        url: site,
        codeRepository: repository,
        programmingLanguage: "Swift",
        runtimePlatform: platform,
        license: "https://spdx.org/licenses/MIT.html",
        version,
        dateModified: release[2],
        image,
        author: { "@id": ids.person },
        maintainer: { "@id": ids.person },
      },
    ];
  }
  const headline = title.replace(/ · AgentKit$/, "");
  return [
    {
      "@type": kinds[page].type,
      "@id": `${urlOf(page)}#page`,
      url: urlOf(page),
      mainEntityOfPage: urlOf(page),
      ...(kinds[page].type === "WebPage" ? { name: headline } : { headline }),
      description,
      inLanguage: "en",
      dateModified: release[2],
      image,
      isPartOf: { "@type": "WebSite", "@id": ids.website, url: site, name: "AgentKit" },
      about: { "@type": "SoftwareSourceCode", "@id": ids.code, name: "AgentKit", codeRepository: repository, version },
      author: person,
      publisher: person,
    },
    breadcrumb(page),
  ];
}
// The lines of a page's head that say what it is and where it lives.
function seo(page) {
  const { title, description } = meta[page];
  // GitHub Pages serves 404.html for every missing path, however deep, so its links start from the site's root.
  if (!kinds[page]) return [themeColor, '  <meta name="robots" content="noindex">', `  <base href="${new URL(site).pathname}">`].join("\n");
  const property = (name, content) => `  <meta property="${name}" content="${escape(content)}">`;
  const named = (name, content) => `  <meta name="${name}" content="${escape(content)}">`;
  const data = JSON.stringify({ "@context": "https://schema.org", "@graph": structuredData(page) }).replaceAll("<", "\\u003c");
  return [
    themeColor,
    `  <link rel="canonical" href="${urlOf(page)}">`,
    property("og:type", kinds[page].type === "TechArticle" ? "article" : "website"),
    property("og:site_name", "AgentKit"),
    property("og:title", title),
    property("og:description", description),
    property("og:url", urlOf(page)),
    property("og:locale", "en_US"),
    property("og:image", site + social.path),
    property("og:image:type", "image/png"),
    property("og:image:width", social.width),
    property("og:image:height", social.height),
    property("og:image:alt", social.alt),
    named("twitter:card", "summary_large_image"),
    named("twitter:site", "@hugocxl"),
    named("twitter:creator", "@hugocxl"),
    named("twitter:title", title),
    named("twitter:description", description),
    named("twitter:image", site + social.path),
    named("twitter:image:alt", social.alt),
    '  <link rel="sitemap" type="application/xml" title="Sitemap" href="sitemap.xml">',
    '  <link rel="alternate" type="text/plain" title="llms.txt" href="llms.txt">',
    ...(sources[page] ? [`  <link rel="alternate" type="text/markdown" title="This page as Markdown" href="${markdownOf(page)}">`] : []),
    `  <script type="application/ld+json">${data}</script>`,
  ].join("\n");
}

// A Markdown page as served beside its HTML: the same file, with links that work from the site.
function markdownFor(source) {
  return read(source).replace(/\]\(([^)\s]+)\)/g, (link, href) => {
    if (/^(https?:|mailto:|#)/.test(href)) return link;
    const [path, hash] = href.split("#");
    const page = pageFor(path);
    const target = page
      ? site + markdownOf(page) + (hash ? `#${hash}` : "")
      : href.replace(/^\.\.\/(.+)$/, `${github}$1`).replace(/^([\w-]+\.md)$/, `${github}website/content/$1`);
    return `](${target})`;
  });
}
// The home page's words as Markdown, for llms-full.txt.
function homeMarkdown(html) {
  const article = new JSDOM(html).window.document.querySelector("main article");
  for (const a of article.querySelectorAll("a[href]")) a.replaceWith(`[${a.textContent.trim()}](${new URL(a.getAttribute("href"), site)})`);
  for (const svg of article.querySelectorAll("svg, .ds-label, .ds-actions, .ds-eyebrow")) svg.remove();
  const text = (el) => el.textContent.replace(/\s+/g, " ").trim();
  const blocks = [];
  for (const el of article.querySelectorAll("h1, .ds-section > h2, .ds-hero > p, .ds-section > p, .ds-grid > li")) {
    if (el.matches("h1")) blocks.push(`## ${text(el)}`);
    else if (el.matches("h2")) blocks.push(`### ${text(el)}`);
    else if (el.matches("li")) blocks.push(`- ${text(el.querySelector("h2, h3"))}. ${text(el.querySelector("p"))}`);
    else blocks.push(text(el));
  }
  // List items sit on consecutive lines.
  return blocks.join("\n\n").replace(/^(- .*)\n(?=\n- )/gm, "$1");
}
const install = `.package(url: "${repository}.git", from: "${version}")`;
// llms.txt (llmstxt.org): what AgentKit is, the facts an assistant is asked for, and where each page is as Markdown.
const llmsIntro = () =>
  [
    "# AgentKit",
    `> ${meta["index.html"].description}`,
    [
      `- Version: ${version}, released ${facts["release-date"]}.`,
      `- Requirements: ${requirements}`,
      `- Install: with Swift Package Manager, add \`${install}\` and the \`AgentKit\` product.`,
      "- Price and license: free and open source under the MIT license.",
      `- Made by: Hugo Corta (https://github.com/hugocxl). Source: ${repository}`,
    ].join("\n"),
  ].join("\n\n");
const llms = () =>
  [
    llmsIntro(),
    "## Docs",
    ["docs.html", "commands.html", "validation.html"].map((page) => `- [${titles[page]}](${site}${markdownOf(page)}): ${meta[page].description}`).join("\n"),
    "## Releases",
    `- [Changelog](${site}${markdownOf("changelog.html")}): ${meta["changelog.html"].description}`,
    "## Optional",
    [
      `- [Home page](${site}): ${meta["index.html"].description}`,
      `- [Full text](${site}llms-full.txt): The home page, docs, commands, validation and changelog in one file.`,
      `- [Source code](${repository}): The Swift package and its example app on GitHub.`,
      `- [Third-party notices](${github}THIRD_PARTY_NOTICES.md): Licenses of code and artwork adapted from other projects.`,
    ].join("\n"),
  ].join("\n\n") + "\n";
const llmsFull = (home) =>
  [
    llmsIntro(),
    `Source: ${site}\n\n${homeMarkdown(home)}`,
    ...Object.keys(sources).map((page) => `---\n\nSource: ${urlOf(page)}\n\n${markdownFor(sources[page]).trim()}`),
  ].join("\n\n") + "\n";
const sitemap = () =>
  [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">',
    // Every page prints the current version, so each one changes with a release.
    ...indexed.map((page) => `  <url><loc>${urlOf(page)}</loc><lastmod>${release[2]}</lastmod></url>`),
    "</urlset>",
  ].join("\n") + "\n";
const manifest = () =>
  JSON.stringify(
    {
      name: "AgentKit",
      short_name: "AgentKit",
      description: meta["index.html"].description,
      start_url: "./",
      display: "browser",
      background_color: colors.light.canvas,
      theme_color: colors.light.canvas,
      icons: [192, 512].map((size) => ({ src: `assets/icon-${size}.png`, sizes: `${size}x${size}`, type: "image/png" })),
    },
    null,
    2,
  ) + "\n";

// ─── Templates ──────────────────────────────────────────────────────────
const partial = (name) => read(`partials/${name}.html`).replace(/\n$/, "");
// Inline artwork after the partials go in, since the masthead carries an icon.
const replaceAsync = async (text, pattern, replace) => {
  const parts = await Promise.all([...text.matchAll(pattern)].map((match) => replace(...match)));
  return text.replace(pattern, () => parts.shift());
};
// {{picture NAME WxH widths="…" sizes="…" alt="…" [eager]}}: the picture's light and dark files
// from assets/pictures/ (scripts/pictures.sh), each shown in its own theme by data-theme-only.
// Only the light one may load with the page; the hidden one waits its turn.
const picture = (_, name, width, height, widths, sizes, alt, eager) => {
  const img = (theme) => {
    const files = widths.split(" ").map((w) => `assets/pictures/${name}-${theme}-${w}.webp ${w}w`);
    const loading = eager && theme === "light" ? 'fetchpriority="high"' : 'loading="lazy"';
    return `<img data-theme-only="${theme}" src="${files.at(-1).split(" ")[0]}" srcset="${files.join(", ")}" sizes="${sizes}" width="${width}" height="${height}" alt="${alt}" ${loading}>`;
  };
  return `<div class="ds-media">${img("light")}${img("dark")}</div>`;
};
// The nav item for the page itself carries aria-current="page".
const masthead = (page) =>
  partial("masthead").replace(/(<nav[\s\S]*?<\/nav>)/, (nav) => nav.replace(`href="${page}"`, `href="${page}" aria-current="page"`));
async function render(page, template, values) {
  let html = template
    .replace(/\{\{head ([^}]*)\}\}/, (_, args) => {
      const attributes = { ...attributesOf(args), seo: seo(page) };
      return partial("head").replace(/\{\{(\w+)\}\}/g, (__, key) => attributes[key] ?? "");
    })
    .replace("{{masthead}}", masthead(page))
    .replace("{{footer}}", partial("footer"))
    .replace(/\{\{picture ([\w-]+) (\d+)x(\d+) widths="([^"]*)" sizes="([^"]*)" alt="([^"]*)"( eager)?\}\}/g, picture);
  html = await replaceAsync(html, /\{\{icon ([\w-]+)\}\}/g, (_, name) => icon(name));
  html = await replaceAsync(html, /\{\{vector ([\w-]+)\}\}/g, (_, name) => vector(name));
  html = html.replace(/\{\{([\w-]+)\}\}/g, (match, key) => (key in values ? values[key] : match));
  const unknown = html.match(/\{\{[^}]*\}\}/);
  if (unknown) throw new Error(`Unknown template value ${unknown[0]}`);
  return html;
}

rmSync(out, { recursive: true, force: true });
mkdirSync(out, { recursive: true });
mkdirSync(`${out}/design`);
for (const file of designFiles) cpSync(join(design, file), `${out}/design/${file}`);
cpSync("site.css", `${out}/site.css`);
// The touch icons and social image are pictures, made by scripts/build-images.mjs and kept in the repository.
cpSync("assets", `${out}/assets`, { recursive: true });
writeFileSync(`${out}/assets/favicon.svg`, await favicon());

const values = {
  ...facts,
  docs: integration.html,
  "docs-title": escape(integration.title),
  commands: commands.html,
  "commands-title": escape(commands.title),
  validation: validation.html,
  "validation-title": escape(validation.title),
  changelog,
};
const titles = { "docs.html": integration.title, "commands.html": commands.title, "validation.html": validation.title };
for (const page of Object.keys(meta)) {
  writeFileSync(`${out}/${page}`, await render(page, read(page), values));
}
for (const [page, source] of Object.entries(sources)) writeFileSync(`${out}/${markdownOf(page)}`, markdownFor(source));
writeFileSync(`${out}/llms.txt`, llms());
writeFileSync(`${out}/llms-full.txt`, llmsFull(read(`${out}/index.html`)));
writeFileSync(`${out}/sitemap.xml`, sitemap());
writeFileSync(`${out}/site.webmanifest`, manifest());
writeFileSync(`${out}/.nojekyll`, "");
console.log(`Built the AgentKit ${version} site.`);
