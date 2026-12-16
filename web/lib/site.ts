import { assert } from "./assert";

// The canonical origin comes from the build environment so that preview deployments can link to
// themselves. Trailing slashes are removed so that every path joins with exactly one slash.
export const SITE_URL = (
  process.env.NEXT_PUBLIC_SITE_URL?.trim() || "https://healthysync.app"
).replace(/\/+$/, "");

export const SITE_NAME = "HealthSync";
export const APP_STORE_ID = "6776575569";
export const APP_STORE_URL = `https://apps.apple.com/app/id${APP_STORE_ID}`;
export const ORGANIZATION_ID = `${SITE_URL}/#organization`;
export const WEBSITE_ID = `${SITE_URL}/#website`;
export const GITHUB_URL = "https://github.com/megabyte0x/healthysync";
export const CONTACT_EMAIL = "dev@megabyte.sh";

assert(!SITE_URL.endsWith("/"), "SITE_URL must not end with a slash");
assert(ORGANIZATION_ID.startsWith(SITE_URL), "ORGANIZATION_ID must live under SITE_URL");
assert(WEBSITE_ID.startsWith(SITE_URL), "WEBSITE_ID must live under SITE_URL");

/**
 * Returns the absolute URL of a site path. The root path maps to the bare origin, without a
 * trailing slash, because that is the canonical form search engines already index.
 */
export function absoluteUrl(path = "/") {
  assert(typeof path === "string", "absoluteUrl path must be a string");

  if (path === "/") {
    return SITE_URL;
  }

  let url: string;
  if (path.startsWith("/")) {
    url = `${SITE_URL}${path}`;
  } else {
    url = `${SITE_URL}/${path}`;
  }
  assert(url.startsWith(`${SITE_URL}/`), "absoluteUrl must join the origin and path with a slash");
  return url;
}
