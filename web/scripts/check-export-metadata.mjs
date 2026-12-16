import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const site = "https://healthysync.app";
const store = "https://apps.apple.com/app/id6776575569";
const pages = [
  { file: "index", path: "", hero: "hero-title", links: [store, "/apple-health-app-sync"] },
  {
    file: "apple-health-app-sync",
    path: "/apple-health-app-sync",
    hero: "resource-title",
    links: [store, "/docs/getting-started"],
    twitterTitle: "Apple Health App Sync for Private APIs"
  },
  {
    file: "apple-health-sync-alternatives",
    path: "/apple-health-sync-alternatives",
    hero: "alternatives-title",
    links: [store, "/apple-health-app-sync"],
    twitterTitle: "Apple Health Sync Alternatives for Private APIs"
  }
];

function metaContent(html, name) {
  return html.match(new RegExp(`<meta name="${name}" content="([^"]+)"`))?.[1];
}

for (const { file, path, hero, links, twitterTitle } of pages) {
  const html = await readFile(new URL(`../out/${file}.html`, import.meta.url), "utf8");
  const head = html.slice(0, html.indexOf("</head>"));
  const heroAttribute = `aria-labelledby="${hero}"`;
  const heroPattern = new RegExp(`<section[^>]*${heroAttribute}[^>]*>(.*?)</section>`, "s");
  const section = html.match(heroPattern)?.[1];
  assert.ok(head.includes(`<link rel="canonical" href="${site}${path}"`), `${file}: canonical`);
  assert.equal(metaContent(head, "apple-itunes-app"), "app-id=6776575569", `${file}: app banner`);
  for (const link of links) {
    assert.ok(section?.includes(`href="${link}"`), `${file}: missing hero link to ${link}`);
  }
  if (twitterTitle) {
    assert.equal(metaContent(head, "twitter:title"), twitterTitle, `${file}: X title`);
    const description = metaContent(head, "description");
    assert.ok(description, `${file}: page description`);
    assert.equal(metaContent(head, "twitter:description"), description, `${file}: X description`);
  }
}

console.log("Exported metadata and hero links verified for 3 landing pages.");
