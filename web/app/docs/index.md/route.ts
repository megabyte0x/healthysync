export const dynamic = "force-static";

import { assert } from "@/lib/assert";
import { guides } from "@/lib/docs";
import { absoluteUrl } from "@/lib/site";

export function GET() {
  const links = guides
    .map((guide) => {
      const url = absoluteUrl(`/docs/${guide.slug}/index.md`);
      return `- [${guide.title}](${url}): ${guide.description}`;
    })
    .join("\n");
  assert(links.length > 0, "the documentation index must list at least one guide");

  const markdown =
    "# HealthSync documentation\n\n" +
    "Set up Apple Health sync with hosted storage or your own server.\n\n" +
    `${links}\n`;
  return new Response(markdown, {
    status: 200,
    headers: {
      "Content-Type": "text/markdown; charset=utf-8",
      "Cache-Control": "public, max-age=0, must-revalidate",
      Link: `<${absoluteUrl("/llms.txt")}>; rel="describedby"`
    }
  });
}
