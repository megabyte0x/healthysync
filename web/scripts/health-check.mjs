// Checks a deployed or local website's health endpoint and exits non-zero when it is unhealthy.
// The check is bounded by a timeout so that a hung server fails the check instead of hanging it.

const healthCheckTimeoutMilliseconds = 10_000;
const siteUrlDefault = "http://localhost:3000";

const siteUrl =
  process.env.SITE_URL?.trim() || process.env.NEXT_PUBLIC_SITE_URL?.trim() || siteUrlDefault;
const url = new URL("/api/health", siteUrl);
const response = await fetch(url, {
  method: "GET",
  redirect: "follow",
  signal: AbortSignal.timeout(healthCheckTimeoutMilliseconds),
});
const body = await response.text();

if (!response.ok) {
  console.error(`Health check failed with HTTP ${response.status}`);
  console.error(body);
  process.exit(1);
}

// A body that is not JSON is an operating error from the server, so it fails the check.
let parsed;
try {
  parsed = JSON.parse(body);
} catch {
  console.error("Health check returned a body that is not JSON.");
  console.error(body);
  process.exit(1);
}
if (!parsed?.ok) {
  console.error("Health check returned ok=false.");
  console.error(body);
  process.exit(1);
}

console.log(JSON.stringify(parsed, null, 2));
