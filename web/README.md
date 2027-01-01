# HealthSync website

The public HealthSync website is a Next.js static export hosted on Cloudflare Pages.
The iPhone app and private health-data backend are separate from this public site.

Public URLs:

- Website: https://healthysync.app
- App Store: https://apps.apple.com/app/id6776575569
- Privacy policy: https://healthysync.app/privacy
- Terms of use: https://healthysync.app/terms
- Support: https://healthysync.app/support
- Documentation: https://healthysync.app/docs
- Agent documentation index: https://healthysync.app/llms.txt

Documentation content lives in `lib/docs.ts`. HTML guides under `/docs/<slug>` and
Markdown versions under `/docs/<slug>/index.md` share the same source. Adding a guide
there includes it in navigation, the sitemap, and `llms.txt`.

## Design

The site uses the app's colors, and they carry the app's meaning: mint is saved, amber is
waiting, coral has failed. Rethink Sans sets the text and Geist Mono sets code and records.
The tokens are at the top of `app/globals.css`.

The home page follows one sample day from `lib/sampleDay.ts`. The charts, the batch, and the
code samples all quote it, so change a number there and nowhere else. The list of types in
`lib/healthTypes.ts` mirrors `HealthDataType` in the iPhone app.

## Run locally

Use Node.js 22.12 or later for Wrangler.

```bash
npm ci
npm run dev
```

Open `http://localhost:3000`.

## Cloudflare Pages deployment

The `healthysync` Pages project builds from `web/` with `npm run build` and
serves the `out/` directory. The canonical public URL is `https://healthysync.app`;
`NEXT_PUBLIC_SITE_URL` can override it for local checks.

For a manual production deployment after authenticating with `npx wrangler login`:

```bash
npm ci
npm run build
npm run deploy
```

`wrangler.jsonc` records the Pages project configuration. `public/_headers` supplies
security headers, allows the Cloudflare analytics beacon, and advertises `llms.txt`.
`functions/_middleware.js` sends `www` and the production Pages hostname to the apex
domain while preserving the path and query string.
The Pages Function in `functions/api/health.js` serves the live health check; the
Next.js route provides the same response shape during local development.

Cloudflare Web Analytics is enabled for the `healthysync.app` zone with automatic
script injection. Do not add a second beacon to the app layout. Website analytics
measures visits and performance and does not access Apple Health data. View reports
in the Cloudflare dashboard under Web Analytics → healthysync.app.

The former `healthysync.megabyte.sh` hostname redirects permanently to the new domain.
GitHub Pages documentation entry points also point readers to the canonical site.

## HealthSync Plus billing

`/billing` is a static checkout page. It calls the hosted Worker to create a Dodo session
without a workspace token and returns buyers to `/billing/success` for redemption instructions.
Dodo sends the license email; no Dodo credentials are set on the website. Set
`NEXT_PUBLIC_API_BASE_URL` at build time to point the browser at an isolated Worker during
testing. For a Pages staging deployment, allow that Worker origin in `public/_headers`;
local Next.js development does not serve the Pages headers. See the
[Worker's Dodo setup guide](../cloudflare/README.md#dodo-payments-web-checkout-and-license-redemption)
for sandbox and approval gates.

## Verification

```bash
npm run typecheck
npm run build
npm run check:metadata
SITE_URL=https://healthysync.app npm run health
```
