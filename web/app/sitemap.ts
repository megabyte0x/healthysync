export const dynamic = "force-static";

import type { MetadataRoute } from "next";
import { assert } from "@/lib/assert";
import { guides } from "@/lib/docs";
import { absoluteUrl } from "@/lib/site";

const pagePaths = [
  "/",
  "/apple-health-app-sync",
  "/apple-health-sync-alternatives",
  "/privacy",
  "/terms",
  "/support",
  "/billing",
  "/docs"
];

export default function sitemap(): MetadataRoute.Sitemap {
  const guidePaths = guides.map((guide) => `/docs/${guide.slug}`);
  const paths = [...pagePaths, ...guidePaths];
  assert(new Set(paths).size === paths.length, "every sitemap path must be unique");

  // Omit lastmod unless a route has a verifiable content-update timestamp. A
  // request-time value incorrectly tells crawlers that every page changed on every build.
  const entries = paths.map((path) => ({ url: absoluteUrl(path) }));
  assert(entries.length === pagePaths.length + guides.length, "the sitemap lists every page");
  return entries;
}
