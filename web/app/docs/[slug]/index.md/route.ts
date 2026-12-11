export const dynamic = "force-static";

import { assert } from "@/lib/assert";
import { findGuide, guideMarkdown, guides } from "@/lib/docs";
import { absoluteUrl } from "@/lib/site";

export function generateStaticParams() {
  const params = guides.map(({ slug }) => ({ slug }));
  assert(params.length === guides.length, "every guide must get a Markdown route");
  return params;
}

export async function GET(_request: Request, { params }: { params: Promise<{ slug: string }> }) {
  const { slug } = await params;
  // The slug comes from the URL, so an unknown one is a 404, not an assertion.
  const guide = findGuide(slug);
  if (!guide) {
    return new Response("Guide not found", { status: 404 });
  }

  const markdown = guideMarkdown(guide);
  assert(markdown.length > 0, "a guide must render to non-empty Markdown");
  return new Response(markdown, {
    status: 200,
    headers: {
      "Content-Type": "text/markdown; charset=utf-8",
      "Cache-Control": "public, max-age=0, must-revalidate",
      Link: `<${absoluteUrl("/llms.txt")}>; rel="describedby"`
    }
  });
}
