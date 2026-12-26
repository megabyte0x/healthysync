# Hosted HealthSync API

`src/` implements the official hosted API at `https://api.healthysync.app`. It runs as a Cloudflare Worker backed by D1, with separate upload and read-only agent tokens per workspace. The [upload contract](../backend/UPLOAD_API.md) is shared with the [self-hosted FastAPI backend](../backend/README.md), which is a separate deployment.

## Development

Run from the repository root with Node.js 22.12 or later. The Worker uses the pinned Wrangler and TypeScript dependencies in `web/`.

```bash
npm ci --prefix web
npm --prefix cloudflare run typecheck
npm --prefix cloudflare test
npm --prefix cloudflare run dry-run
```

The tests use local data and cover the Worker, summary cache, workspace moves and legacy Supabase forwarding function. See the [sharding cutover runbook](../docs/operations/cloudflare-shards.md) for the approval gates and commands, the [hosted operations runbook](../docs/operations/cloudflare-hosted.md) for recovery, and the [legacy migration guide](https://healthysync.app/docs/agent-access#cloudflare-migration) for agents still configured with the old URL.

## Dodo Payments web checkout and license redemption

A web buyer never types a key into the app, because Apple's guideline 3.1.1 bars license keys
as a way to unlock one. Dodo's key is only the code of the purchase: Dodo adds it to the
`/billing/success` address and emails it, the page puts it in a
`com.megabyte0x.healthsync://plus?purchase=<code>` link, and the app sends it to
`/api/hosted/billing/redeem-license`.

Keep checkout off on the production Worker until Team approves launch. The public
checkout route is disabled unless `DODO_LICENSE_CHECKOUT_ENABLED=true`, and Dodo mode
defaults to `test_mode`. Use separate Dodo credentials, products and D1 data for sandbox
verification; never send test subscriptions to a production Worker or directory.

1. Turn on **Adaptive Currency** in the Dodo test-mode dashboard (Settings → Pricing), and
   review the **Purchasing power parity** country percentages there. Then run
   `DODO_PAYMENTS_API_KEY=<test key> node cloudflare/scripts/dodo-setup-products.mjs`
   after `npm --prefix cloudflare ci`. It creates (or updates) a **License Key** entitlement
   with one activation and no separate expiry, plus recurring USD products for HealthSync
   Plus: $5 billed monthly and $15 billed yearly, both with purchasing power parity on and
   the entitlement attached. Dodo emails the key, and the activation message points to the
   website's `/billing/success` page. Running it again updates that message, so run it for live
   mode when that page and the app version that opens its link are out. The script prints the
   two product IDs for step 2. It refuses live mode unless you pass `--live`.
2. Apply `directory/0004_dodo_license_redemption.sql` in the isolated **directory** D1
   (not the health shards). Set Worker secrets `DODO_PAYMENTS_API_KEY` and
   `DODO_PAYMENTS_WEBHOOK_KEY` from the same Dodo environment. Set
   `DODO_PRODUCT_ID_MONTHLY` and `DODO_PRODUCT_ID_YEARLY` to the corresponding products.
   Keep `DODO_PAYMENTS_ENVIRONMENT=test_mode` in sandbox. Set
   `BILLING_ALLOWED_RETURN_URLS` to include the website's exact `/billing/success` URL
   (no trailing slash) as well as its existing `/billing` portal return URL.
3. Configure a Dodo webhook at the target Worker's `/api/webhooks/dodo`. Subscribe to
   subscription lifecycle events (activation, renewal, update, plan change, past due, hold,
   pause/resume, cancellation, failure and expiry) and `refund.succeeded`. The production
   endpoint would be `https://api.healthysync.app/api/webhooks/dodo` after approval.
4. Enable the public checkout flag in the sandbox and set `BILLING_LAUNCH_AT` to a time and
   `BILLING_ENFORCEMENT_MODE=enforce` there to smoke-test actual access gating. Complete a test purchase, verify Dodo sends the
   key, open its link on an iPhone, check that the workspace reports Plus, and exercise cancellation
   and refund. Checkout redirects alone never grant access. The server stores a keyed hash
   of the license, not the plaintext key; a successful claim is bound to one stable billing
   workspace and survives a hosted workspace reset. A full subscription-payment refund
   revokes access for the refunded subscription; a partial refund does not. If terminating a
   subscription after a refund, also cancel renewal in Dodo.
5. Check PPP: `GET /api/hosted/billing/prices` returns each plan's local price for the
   visitor's Cloudflare country, from Dodo's checkout preview (cached per country for an hour,
   five minutes after a failed lookup). The website shows it on `/billing`; checkout itself
   is priced by Dodo from the billing country, so the page never sends a price. With checkout
   off, an unknown country or a failed lookup, the route returns the $5 and $15 list prices.
   A subscriber renews at the price they signed up at.
6. After explicit launch approval, repeat setup with live-mode products, keys and webhook
   signing secret, apply the directory migration to the approved target, and only then
   enable checkout with `DODO_PAYMENTS_ENVIRONMENT=live_mode`. Apple In-App Purchase is
   independent of Dodo credentials and remains available in the iOS app.

## Who needs a plan, and when

There is no trial. `BILLING_LAUNCH_AT` separates current workspaces from new ones:

| Workspace | Access without a plan |
| --- | --- |
| Created before `BILLING_LAUNCH_AT` | Until `BILLING_GRACE_DAYS` (14) after it |
| Created at or after it | None: sync, agent reads and token rotation return `402` |

Resetting a workspace keeps its first end date, and nothing stored is deleted when access stops.

Turning it on takes two settings, both with explicit approval. The launch date alone makes the
status route report the end date, so the app shows the notice while access stays open.
`BILLING_ENFORCEMENT_MODE=enforce` then refuses access. It has no effect without a valid launch
date, because every current workspace would lose access at once. Set the launch date to a time
after app version 1.1.0 is in the App Store: earlier versions cannot show the notice or sell a plan.

## Hosted admission and deletion behavior

- The [Workers rate-limit bindings](https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/) admit workspace provisioning by Cloudflare's `CF-Connecting-IP` (10 requests per 60 seconds) and protected routes by the HMAC of the bearer (300 per 60 seconds across routes). They run before body parsing or D1 auth and return `429` with `Retry-After`. Counters are approximate and per Cloudflare location; the D1 storage bound is separate. The Supabase bridge keeps the bearer and upstream status/headers. It does not supply a trusted original IP: bridged anonymous requests can share an egress-IP bucket. Do not key by `X-Forwarded-For` or another caller-controlled header.
- The directory routes a workspace to one D1 shard, without a per-workspace ingest quota. Migration `0007` removes the old growth ledger while keeping the deletion and generation-order safeguards in `0006`. New workspaces go to eligible shards with headroom; existing data stays in place until a verified move. Request/query limits still apply and do not discard stored data.
- `health-data` allows up to **300,000 candidate metric/workout rows** per uncached summary, including rows excluded by `end_at`. On overflow it returns `503` without partial summaries; callers can narrow dates or types or use the paged record endpoints. An aggregate is preferred only with a `healthkit:aggregate:<matching-type>:<valid-day>` ID, `daily_sum` or `daily_average` in `aggregation`, and `aggregation_period=day`. This recognizes the app's format, not a trusted attestation from HealthKit. Raw UUIDs always remain ordinary samples. Date grouping still uses the export timezone, not the date encoded in the ID.
- D1 commits a deletion and its durable tombstone in the same authorization-guarded batch as record writes. The scope is workspace, device, kind and ID. HealthKit UUIDs are not reused, so a deletion for `healthkit:<UUID>` wins permanently, regardless of device clock, retry time or a later-generated backfill. Reusable IDs allow a correction with `generated_at` strictly newer than their deletion; a stale delete cannot erase a newer row. At equal timestamps a delete wins, except for a deliberate delete-and-replace in the same export with no competing delete. Retries must keep their export ID and original `generated_at`; a reused export ID with a changed timestamp returns `409`. This ordering for reusable IDs assumes a consistently ordered device clock. Backwards clock jumps can make updates look stale after a delete, and received time cannot establish freshness. Deletes accepted before migration cannot be reconstructed from the hosted rows. Retain tombstones for the workspace lifetime; reset removes the whole workspace and its tombstones.

## Production release recovery — Team approval required

Cloudflare deployment `ea095bb8-2df1-4fd9-ad33-fac41135259d` serves version `338702b7-a024-4381-86ee-e662fa75da5f` at 100%. Its version/settings metadata and deployed JavaScript supplied the missing Apple transaction and notification routes, plan and app config routes, paywall ingest policy and Analytics Engine reporting. The original TypeScript was not found in Git; the recovered code is a reconstruction from the live bundle. The live feature settings were `MINIMUM_APP_VERSION=1.0`, `LATEST_APP_VERSION=1.0.3`, and `PAYWALL_STATE=off`, with no launch timestamp. The config endpoint reports the minimum; the live Worker does not reject requests based on that version.

Original D1 schema and migration metadata confirmed `0001`–`0005` applied and `0006` not applied. The recovered `0005_paywall.sql` is schema-equivalent to the live table and index; the unpublished original file was not recovered byte for byte. At cutover, copy and verify existing entitlements into the directory. A stable billing ID preserves entitlements across shard moves and workspace resets without a cross-database entitlement transfer. The directory enforces the five-workspace purchase limit and applies notifications across all attached workspaces. New health shards can apply the full historical migration chain; their local entitlement tables are not used by the routed Worker.

The sharding change does not enable the paywall or add a retention policy. The recovered trial, free state and 30-day ingest window were removed on 25 December 2026: there is no trial, and access follows [Who needs a plan, and when](#who-needs-a-plan-and-when). Analytics events retain their deployed names and shape; the daily-active check is shard-local and can count a device on two shards if it syncs to both on the same UTC day. Review these differences, size headroom with synthetic load, and follow the [approval-gated cutover runbook](../docs/operations/cloudflare-shards.md).
