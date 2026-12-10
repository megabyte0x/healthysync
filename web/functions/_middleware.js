// Every alternate hostname redirects permanently to the canonical origin, so that search engines
// index one copy of each page. The path and query string are kept.
const canonicalHostname = "healthysync.app";
const alternateHostnames = ["www.healthysync.app", "healthysync.pages.dev"];

export function onRequest(context) {
  const url = new URL(context.request.url);
  if (alternateHostnames.includes(url.hostname)) {
    url.protocol = "https:";
    url.hostname = canonicalHostname;
    return Response.redirect(url.toString(), 301);
  } else {
    return context.next();
  }
}
