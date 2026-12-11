// The live health check for Cloudflare Pages. It is never cached or indexed, so every request
// shows whether the deployment is answering right now.
export function onRequestGet() {
  const body = { ok: true, service: "healthsync-website", time: new Date().toISOString() };
  return Response.json(body, {
    status: 200,
    headers: { "Cache-Control": "no-store", "X-Robots-Tag": "noindex" }
  });
}
