export const dynamic = "force-static";

import type { MetadataRoute } from "next";
import { assert } from "@/lib/assert";
import { absoluteUrl } from "@/lib/site";

export default function robots(): MetadataRoute.Robots {
  const sitemapUrl = absoluteUrl("/sitemap.xml");
  assert(sitemapUrl.endsWith("/sitemap.xml"), "robots.txt must point at the sitemap");

  return {
    rules: {
      userAgent: "*",
      allow: "/",
      disallow: ["/api/"]
    },
    sitemap: sitemapUrl
  };
}
