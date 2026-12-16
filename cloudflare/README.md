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

## Hosted admission and deletion behavior

- The [Workers rate-limit bindings](https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/) admit workspace provisioning by Cloudflare's `CF-Connecting-IP` (10 requests per 60 seconds) and protected routes by the HMAC of the bearer (300 per 60 seconds across routes). They run before body parsing or D1 auth and return `429` with `Retry-After`. Counters are approximate and per Cloudflare location; the D1 storage bound is separate. The Supabase bridge keeps the bearer and upstream status/headers. It does not supply a trusted original IP: bridged anonymous requests can share an egress-IP bucket. Do not key by `X-Forwarded-For` or another caller-controlled header.
- The directory routes a workspace to one D1 shard, without a per-workspace ingest quota. Migration `0007` removes the old growth ledger while keeping the deletion and generation-order safeguards in `0006`. New workspaces go to eligible shards with headroom; existing data stays in place until a verified move. Request/query limits still apply and do not discard stored data.
- `health-data` allows up to **300,000 candidate metric/workout rows** per uncached summary, including rows excluded by `end_at`. On overflow it returns `503` without partial summaries; callers can narrow dates or types or use the paged record endpoints. An aggregate is preferred only with a `healthkit:aggregate:<matching-type>:<valid-day>` ID, `daily_sum` or `daily_average` in `aggregation`, and `aggregation_period=day`. This recognizes the app's format, not a trusted attestation from HealthKit. Raw UUIDs always remain ordinary samples. Date grouping still uses the export timezone, not the date encoded in the ID.
- D1 commits a deletion and its durable tombstone in the same authorization-guarded batch as record writes. The scope is workspace, device, kind and ID. HealthKit UUIDs are not reused, so a deletion for `healthkit:<UUID>` wins permanently, regardless of device clock, retry time or a later-generated backfill. Reusable IDs allow a correction with `generated_at` strictly newer than their deletion; a stale delete cannot erase a newer row. At equal timestamps a delete wins, except for a deliberate delete-and-replace in the same export with no competing delete. Retries must keep their export ID and original `generated_at`; a reused export ID with a changed timestamp returns `409`. This ordering for reusable IDs assumes a consistently ordered device clock. Backwards clock jumps can make updates look stale after a delete, and received time cannot establish freshness. Deletes accepted before migration cannot be reconstructed from the hosted rows. Retain tombstones for the workspace lifetime; reset removes the whole workspace and its tombstones.

## Production release recovery — Team approval required

Cloudflare deployment `ea095bb8-2df1-4fd9-ad33-fac41135259d` serves version `338702b7-a024-4381-86ee-e662fa75da5f` at 100%. Its version/settings metadata and deployed JavaScript supplied the missing Apple transaction and notification routes, plan and app config routes, paywall ingest policy and Analytics Engine reporting. The original TypeScript was not found in Git; the recovered code is a reconstruction from the live bundle. The live feature settings were `MINIMUM_APP_VERSION=1.0`, `LATEST_APP_VERSION=1.0.3`, and `PAYWALL_STATE=off`, with no launch timestamp. The config endpoint reports the minimum; the live Worker does not reject requests based on that version.

Original D1 schema and migration metadata confirmed `0001`–`0005` applied and `0006` not applied. The recovered `0005_paywall.sql` is schema-equivalent to the live table and index; the unpublished original file was not recovered byte for byte. At cutover, copy and verify existing entitlements into the directory. A stable billing ID preserves entitlements across shard moves and workspace resets without a cross-database entitlement transfer. The directory enforces the five-workspace purchase limit and applies notifications across all attached workspaces. New health shards can apply the full historical migration chain; their local entitlement tables are not used by the routed Worker.

The sharding change does not enable the paywall or add a retention policy. The recovered 30-day ingest window applies only if the existing paywall is explicitly enforced and the workspace is in the free state. Analytics events retain their deployed names and shape; the daily-active check is shard-local and can count a device on two shards if it syncs to both on the same UTC day. Review these differences, size headroom with synthetic load, and follow the [approval-gated cutover runbook](../docs/operations/cloudflare-shards.md).
