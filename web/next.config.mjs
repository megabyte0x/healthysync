import { fileURLToPath } from "node:url";

// Turbopack takes this directory as its root explicitly, so that it never guesses a root higher up
// in a repository that also holds the iOS app, the backends and the release scripts.
const projectRoot = fileURLToPath(new URL(".", import.meta.url));

/** @type {import('next').NextConfig} */
const nextConfig = {
  // The site is a static export served by Cloudflare Pages from `out/`, so there is no Next.js
  // server at runtime and images cannot be optimized on request.
  output: "export",
  images: { unoptimized: true },
  turbopack: { root: projectRoot }
};

export default nextConfig;
