export const dynamic = "force-static";

import { NextResponse } from "next/server";
import { assert } from "@/lib/assert";

// The static export renders this route once at build time, so `time` records when the site was
// built. The Cloudflare Pages function in functions/api/health.js answers live requests.
export function GET() {
  const time = new Date().toISOString();
  assert(time.endsWith("Z"), "the health timestamp must be in UTC");

  return NextResponse.json(
    {
      ok: true,
      service: "healthsync-website",
      time
    },
    {
      status: 200,
      headers: {
        "Cache-Control": "no-store"
      }
    }
  );
}
