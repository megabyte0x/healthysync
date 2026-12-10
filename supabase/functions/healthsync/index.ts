// The legacy Supabase endpoint forwards every request, byte for byte, to the hosted Cloudflare
// API, so that installed apps and external agents that still use the old URL keep working. The
// upstream origin is fixed: no part of a request can choose another host. One deadline covers
// the whole exchange, including a response body that stalls while it streams.

const upstreamOrigin = "https://api.healthysync.app";
const timeoutMilliseconds = 60_000;
const unavailableMessage = "Hosted service temporarily unavailable";
const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type, x-app-version, x-device-id",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};
// Hop-by-hop headers describe one connection, so a proxy must not forward them.
const hopByHopHeaders = [
  "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
  "te", "trailer", "transfer-encoding", "upgrade", "host",
];
// Supabase serves the function under either prefix; requests may also arrive without one.
const pathPrefixes = ["/functions/v1/healthsync", "/healthsync"];

// This file runs in a sandbox that cannot import modules, so it carries its own assertion.
class AssertionError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "AssertionError";
  }
}

function assert(condition: unknown, message: string): asserts condition {
  if (!condition) {
    throw new AssertionError(message);
  }
}

Deno.serve(async (request: Request): Promise<Response> => {
  if (request.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: corsHeaders });
  }
  const exchange = new Exchange(request);
  try {
    if (request.signal.aborted) {
      exchange.fail();
      return unavailable();
    }
    const response = await fetch(upstreamTarget(request), {
      method: request.method,
      headers: upstreamHeaders(request),
      body: request.method === "GET" || request.method === "HEAD" ? undefined : request.body,
      redirect: "manual",
      signal: exchange.abort.signal,
    });
    if (exchange.abort.signal.aborted) {
      // The body is abandoned; a failed cancel changes nothing for the client.
      void response.body?.cancel().catch(() => {});
      return unavailable();
    }
    const init = {
      status: response.status,
      statusText: response.statusText,
      headers: downstreamHeaders(response.headers),
    };
    if (!response.body || request.method === "HEAD") {
      exchange.cleanup();
      // The body is not forwarded; a failed cancel changes nothing for the client.
      void response.body?.cancel().catch(() => {});
      return new Response(null, init);
    }
    return new Response(exchange.stream(response.body), init);
  } catch {
    // Every upstream failure, including an assertion, answers with the same 503.
    exchange.fail();
    return unavailable();
  }
});

// One proxied exchange: its deadline, its upstream abort and its streamed response body.
class Exchange {
  readonly abort = new AbortController();
  private reader: ReadableStreamDefaultReader<Uint8Array> | undefined;
  private output: ReadableStreamDefaultController<Uint8Array> | undefined;
  private finished = false;
  private readonly timer: ReturnType<typeof setTimeout>;

  constructor(private readonly request: Request) {
    // Keep the deadline alive through streaming, including a stalled response body.
    this.timer = setTimeout(this.fail, timeoutMilliseconds);
    request.signal.addEventListener("abort", this.fail, { once: true });
  }

  cleanup = () => {
    this.finished = true;
    clearTimeout(this.timer);
    this.request.signal.removeEventListener("abort", this.fail);
  };

  fail = () => {
    if (this.finished) {
      return;
    }
    this.cleanup();
    assert(this.finished, "A failed exchange is finished");
    this.abort.abort(new Error(unavailableMessage));
    this.output?.error(new Error(unavailableMessage));
    // The exchange already failed; a failed cancel has nothing left to report.
    void this.reader?.cancel().catch(() => {});
  };

  stream(body: ReadableStream<Uint8Array>): ReadableStream<Uint8Array> {
    assert(this.reader === undefined, "An exchange streams one body");
    const reader = body.getReader();
    this.reader = reader;
    return new ReadableStream<Uint8Array>({
      start: (controller) => {
        this.output = controller;
      },
      pull: async (controller) => {
        try {
          const chunk = await reader.read();
          if (this.finished) {
            return;
          }
          if (chunk.done) {
            this.cleanup();
            controller.close();
          } else {
            controller.enqueue(chunk.value);
          }
        } catch {
          this.fail();
        }
      },
      cancel: async () => {
        this.cleanup();
        this.abort.abort(new Error(unavailableMessage));
        // The client stopped reading; a failed cancel has nobody left to tell.
        await reader.cancel().catch(() => {});
      },
    });
  }
}

function upstreamTarget(request: Request): URL {
  const incoming = new URL(request.url);
  let path = incoming.pathname;
  for (const prefix of pathPrefixes) {
    if (path === prefix || path.startsWith(prefix + "/")) {
      path = path.slice(prefix.length) || "/";
      break;
    }
  }
  assert(path.startsWith("/"), "A forwarded path is absolute");
  // Assign the path on a fixed URL: a leading // must never select another host.
  const target = new URL(upstreamOrigin);
  target.pathname = path;
  target.search = incoming.search;
  assert(target.origin === upstreamOrigin, "The upstream origin never changes");
  return target;
}

function upstreamHeaders(request: Request): Headers {
  const headers = proxyHeaders(request.headers);
  headers.set("Accept-Encoding", "identity");
  return headers;
}

function downstreamHeaders(source: Headers): Headers {
  const headers = proxyHeaders(source);
  // Fetch can decompress upstream bytes while retaining their original framing.
  headers.delete("Content-Encoding");
  headers.delete("Content-Length");
  for (const [name, value] of Object.entries(corsHeaders)) {
    if (!headers.has(name)) {
      headers.set(name, value);
    }
  }
  assert(headers.has("Access-Control-Allow-Origin"), "Responses always carry CORS headers");
  return headers;
}

// The runtime's header size limit bounds the names listed in the Connection header.
function proxyHeaders(source: Headers): Headers {
  const headers = new Headers(source);
  const connectionHeaders = (headers.get("connection") ?? "").split(",");
  const listed = connectionHeaders.map((name) => name.trim()).filter(Boolean);
  for (const name of [...listed, ...hopByHopHeaders]) {
    headers.delete(name);
  }
  assert(!headers.has("connection"), "Hop-by-hop headers are never forwarded");
  assert(!headers.has("host"), "The host header is never forwarded");
  return headers;
}

function unavailable(): Response {
  return new Response(JSON.stringify({ detail: unavailableMessage }), {
    status: 503,
    headers: {
      ...corsHeaders,
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
      "Retry-After": "5",
    },
  });
}
