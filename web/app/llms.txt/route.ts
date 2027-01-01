export const dynamic = "force-static";

import { assert } from "@/lib/assert";
import { guides } from "@/lib/docs";
import { absoluteUrl, APP_STORE_URL, GITHUB_URL } from "@/lib/site";

// llms.txt is the entry point that AI assistants read first, so it links every Markdown guide and
// states the facts an assistant most often gets wrong, such as which token is read-only.

const guideLines = guides.map((guide) => {
  const url = absoluteUrl(`/docs/${guide.slug}/index.md`);
  return `- [${guide.title}](${url}): ${guide.description}`;
});

const lines = [
  "# HealthSync",
  "",
  "> HealthSync is an iPhone app that syncs selected Apple Health data from HealthKit to " +
    "hosted HealthSync storage or a backend the user controls.",
  "",
  "HealthSync is a data sync utility, not a medical device. It does not provide medical " +
    "advice, diagnosis, or treatment.",
  "",
  `Canonical website: ${absoluteUrl("/")}`,
  "",
  "## Setup and agent documentation",
  "",
  `- [Documentation index](${absoluteUrl("/docs/index.md")}): Choose a setup guide. ` +
    `Human-readable documentation starts at ${absoluteUrl("/docs")}.`,
  guideLines.join("\n"),
  "",
  "## Primary pages",
  "",
  `- [Apple Health app sync guide](${absoluteUrl("/apple-health-app-sync")}): How HealthSync ` +
    "reads selected HealthKit data on-device and uploads queued JSON batches to a private API.",
  `- [Apple Health sync alternatives](${absoluteUrl("/apple-health-sync-alternatives")}): ` +
    "A sourced comparison of private-API, webhook, and export options.",
  `- [Privacy policy](${absoluteUrl("/privacy")}): What HealthSync may process and how users ` +
    "control Health permissions.",
  `- [Terms of use](${absoluteUrl("/terms")}): What HealthSync Plus covers, how it renews, ` +
    "cancelling, refunds, and what happens to stored data when a plan ends.",
  `- [Support](${absoluteUrl("/support")}): Setup and troubleshooting guidance for HealthKit ` +
    "permissions and backend sync.",
  `- [App Store listing](${APP_STORE_URL}): Download HealthSync for iPhone.`,
  `- [Source repository](${GITHUB_URL}): Open source code and ` +
    "implementation context.",
  "",
  "## Facts",
  "",
  "- Apple Health permissions are requested only inside the iOS app.",
  "- Users choose which supported HealthKit data types to sync.",
  "- The website does not read or store Apple Health data.",
  "- The configured backend URL and token determine where selected data is sent.",
  "- Standard self-hosted API_TOKEN credentials permit uploads and reads; they are not " +
    "read-only agent credentials.",
  "- Hosted agents use the complete private agent endpoint and a separate read-only agent " +
    "token. Preserve any URL path prefix.",
  "- Never request database credentials or ingest tokens for a read-only agent integration.",
  "",
  "Last reviewed: 2026-10-22",
  ""
];

const content = lines.join("\n");

assert(guideLines.length === guides.length, "llms.txt must link every guide");
assert(content.startsWith("# HealthSync\n"), "llms.txt must start with its title");
assert(content.endsWith("\n"), "llms.txt must end with a newline");

export function GET() {
  return new Response(content, {
    status: 200,
    headers: {
      "Cache-Control": "public, max-age=0, must-revalidate",
      "Content-Type": "text/plain; charset=utf-8"
    }
  });
}
