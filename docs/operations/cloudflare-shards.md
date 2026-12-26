# Hosted D1 sharding cutover

**Review only. No command in the production section may be run without explicit Team approval.** The missing billing, paywall, app config, and usage behavior was reconstructed from the [active release](../../cloudflare/README.md#production-release-recovery--team-approval-required), not from the original TypeScript.

## What changes

`DIRECTORY` stores routing state, workspace → binding and state, token HMAC → workspace, legacy request admissions, and move journals. The hash is only a locator: the selected shard verifies kind, workspace and revocation, and still checks authorization in the same transaction as writes. The Worker registers a route before returning newly issued tokens; a failed/ambiguous issue may leave an inert directory entry but does not grant access. Do not retire the existing HMAC secret, rewrite opaque tokens, or change the public endpoint.

> **Retired (Dec 19, 2026).** Every workspace was moved off `DB` with `move-retain-source`, routes and uploads were verified, and the original `healthsync-hosted` database (`d66fac78-…`) was deleted. The Worker no longer needs a `DB` binding: `/health` checks the directory and every bound shard, and a route left on `DB` fails closed with `503`. The paragraphs below describe the cutover as it ran. The `DB` entry in an admin config now points at the empty `healthsync-hosted-stub`.

`DB` is the original `healthsync-hosted`, initially read-only through this Worker. Existing workspaces remain readable there without updating token-use timestamps or summary-cache state. They resume uploads on the destination once moved; merely deploying the new Worker **does not fix uploads for an unmoved legacy workspace**. Start with affected active workspaces, then move the remainder in batches. New workspaces provision on the smallest eligible shard below **8 GB** (D1 `size_after`), never on `DB` by default. The threshold reserves shard headroom; it is not a quota or a hard reservation. Alert before it is reached, stop assigning new workspaces to a pressured shard with `shards.provision=0`, and add bindings or rebalance before the physical D1 limit. Existing workspaces continue ingest on writable shards until that physical limit.

Health rows, syncs, devices, token records and tombstones stay together by workspace. Aggregates and reads keep the existing API; nothing is downsampled. A single workspace must fit on a D1 database, including indexes and write headroom. A workspace that outgrows an empty shard needs finer-grained partitioning; adding more workspace shards alone cannot solve that case. Size each candidate before moving it; if unknown, rehearse with its maximum expected synthetic volume.

Entitlements are copied and verified once at bootstrap, then read and written only in the directory, keyed by a stable billing ID across workspace resets. Keeping billing centralized lets transaction and renewal events resolve a purchase across different shards without querying a full original database or doing cross-shard billing writes. Do not re-enable the old billing writer after opening the directory. The recovered paywall setting and its free-tier write window are gone; [the Worker's guide](../../cloudflare/README.md#who-needs-a-plan-and-when) says who needs a plan.

## Local evidence

From the checkout:

```sh
npm ci --prefix web
npm --prefix cloudflare test
npm --prefix cloudflare run typecheck
npm --prefix cloudflare run dry-run
```

The local Miniflare rehearsal covers capacity-aware placement, workspace-scoped writes, a multi-page verified move, restart and cleanup, tombstone replay and existing/rotated tokens. The cutover scenario times bootstrap of 530 synthetic workspaces with 1,060 tokens and 530 entitlements and tests workspace isolation, an undrained request, a racing write, resume, rollback, and source retention. It also covers billing bootstrap, plans after a move and reset, purchase and notification routing with synthetic signature fixtures, malformed JWS rejection, app configuration, and usage events. It does not validate production size/throughput, a genuine Apple-signed transaction, or live notification redelivery.

## Production — Team approval required

### Release gates (before executing any command below)

1. Confirm the active Worker deployment, feature settings and original D1 migration state still match the recovered release. Read-only recovery identified the active version as `338702b7-a024-4381-86ee-e662fa75da5f` and original migrations through `0005` only. Identify every original D1 reader/writer, including Apple notifications and the Supabase bridge. The script accepts a legacy shard with no tombstone table only when it never accepted tombstones. Stop if deployment, settings, schema or writers differ from the reviewed plan.
2. In an isolated synthetic environment, rehearse the reconciled release, the explicit write barrier and request drain for **every** writer, original/new client paths, reset/rotate, billing/version/usage and rollback. Confirm D1 service limits, filesystem/page headroom on each target and read/write costs with representative synthetic volumes. In the signed plan, name the owner, backed-up recovery procedure, maintenance window, drain evidence and destination for each affected workspace. Do not expose health rows, bearer values or token hashes in logs, tickets or PRs.
3. Require Team approval of this sequence and reviewed release artifacts. **The first production mutating command, after approval, is `"$wrangler" d1 create healthsync-directory --location enam` in account `1378ab230486e0367cbcb49a0f4cec1d`.** That command does not touch the current Worker or database. If account, placement requirement, or available shard capacity differs, stop and get the plan revised.

### Prepare empty resources (no change to existing D1 or live Worker)

Run from the reviewed release root, with authorized operator credentials, secret redaction and shell tracing off. Preserve the binding names and paths in `cloudflare/wrangler.jsonc`.

```sh
set -eu
set +x
umask 077
export CLOUDFLARE_ACCOUNT_ID=1378ab230486e0367cbcb49a0f4cec1d
wrangler="$PWD/web/node_modules/.bin/wrangler"
cfg="$PWD/cloudflare/wrangler.jsonc"
"$wrangler" d1 create healthsync-directory --location enam
"$wrangler" d1 create healthsync-shard-1 --location enam
"$wrangler" d1 create healthsync-shard-2 --location enam
```

Record the three returned IDs in the release config, replacing the corresponding placeholders; verify `DB` still has ID `d66fac78-02c1-4012-9bfa-2f3e38644852`. Confirm resource names and account before continuing. The directory has the live billing schema; `0005` creates an unused historical entitlement table on the new health shards.

```sh
"$wrangler" d1 migrations apply DIRECTORY --config "$cfg" --remote
"$wrangler" d1 migrations apply SHARD_1 --config "$cfg" --remote
"$wrangler" d1 migrations apply SHARD_2 --config "$cfg" --remote
```

> The operator scripts named below (`shard-admin.mjs`, `workspace-migration.mjs`, `batch-moves.mjs`) are no longer on `main`, so they never ship with the Worker. Run them from a checkout of commit `687e1ea5ef40`; see [d1-v2-cutover.md](d1-v2-cutover.md).

Create a mode-0600 operator JSON config at `$PWD/.healthsync-backups/shards-admin.json` (directory mode 0700). It must contain the same `account_id`, `compatibility_date` and exactly those four `d1_databases` entries (binding, name, real ID), with `"remote": true` on each. Use the pinned Wrangler; remote bindings start a Wrangler preview proxy. Do not set remote bindings in the release config. Run only one admin process at a time, on a trusted host; its process memory sees copied data. The CLI emits only table counts and state, not row values or digests.

### Brief global freeze, then per-workspace moves (Option C)

For the approved rollout the databases already exist and the shard schemas are installed. Do not recreate them. Apply and verify the pending directory migration `0003_workspace_locks.sql` with `"$wrangler" d1 migrations apply DIRECTORY --config "$cfg" --remote`, then confirm no pending directory migrations. Do not apply anything to `DB`.

1. Stage `original_cfg` with the archived original Worker bundle (from `GET /accounts/{account_id}/workers/scripts/healthsync-api/content/v2`), exact original bindings and settings, and the existing secret binding. Rehearse the artifact on isolated resources first. Put the live Worker into maintenance: `"$wrangler" deploy --config "$original_cfg" --var MIGRATION_STATE:locked`. Verify `/health` reports locked and synthetic API requests cannot read or mutate; suspended or failed notifications must be redelivered after unlock. Apply the reviewed barrier to every other writer; wait for confirmed drain. Verify recoverable original D1 and billing backups/bookmarks per the [hosted operations runbook](cloudflare-hosted.md). Do not run `0006` or `0007` on the full original DB in this initial cutover.
2. Bootstrap routing and the verified entitlement copy on the empty, locked directory. Deploy the shard-aware Worker while still locked. Verify the deployed version, bindings, preserved secret, DNS/bridge and end-to-end locked response before touching any source workspace.

   ```sh
   admin_cfg="$PWD/.healthsync-backups/shards-admin.json"
   node cloudflare/scripts/shard-admin.mjs --team-approved-remote "$admin_cfg" bootstrap
   "$wrangler" deploy --config "$cfg" --var MIGRATION_STATE:active
   ```

3. Open the directory **before** starting any workspace move. Start only the reconciled writers covered by the new routing/lock protocol; keep every other legacy D1 writer disabled. Verify `/health` and smoke-test both endpoints with synthetic workspaces/tokens; compare status, summaries, paginated reads and upload/replay. Monitor 5xx, ingest count and free headroom. Keep operation output and backups private. Apple notifications resume through the new Worker and continue updating directory entitlements during individual moves; workspace-authenticated billing transactions on the moving workspace retry like other authenticated requests.

   ```sh
   node cloudflare/scripts/shard-admin.mjs --team-approved-remote "$admin_cfg" unlock
   ```

4. Move active workspaces first, largest first within that group, then the remaining workspaces, one at a time. Check destination headroom each time. Use only `move-retain-source` for this cutover; plain `move` deletes source data and is not approved.

   ```sh
   node cloudflare/scripts/shard-admin.mjs --team-approved-remote "$admin_cfg" move-retain-source "$workspace_id" DB SHARD_1
   ```

   New requests for just that workspace return `503` with `Retry-After` while its route is `moving`; other workspaces stay available. The mover takes a source fingerprint, locks admission, waits two minutes, and requires that every admitted Worker request has completed before comparing a second source fingerprint. Request admissions do not expire: a wall-clock delay alone is not proof of drain. An undrained or stranded admission is a stop condition; do not remove a record without independent evidence that its request terminated. The mover also compares the source stream during copy to the drained fingerprint. Schedule using drain and the additional source scans, not copy throughput alone. This protocol assumes the original D1 has no external writers; do not re-enable legacy writes or provisioning. Verify each moved route and upload availability before starting the next move. Stop on any failure or runbook discrepancy.

   For a large backlog, `move-retain-source-many` runs the same per-workspace protocol for several workspaces at once from a plan file with one `WORKSPACE TARGET` per line (at most 16 at a time). Size the plan against each destination's headroom before starting. It prints one JSON line per finished move and starts no new move after the first failure; moves already running finish. Treat any failed line as a stop condition and handle that workspace as an interrupted move below. Verify routes and upload availability for the batch once it ends.

   ```sh
   node cloudflare/scripts/shard-admin.mjs --team-approved-remote "$admin_cfg" move-retain-source-many "$plan_file" 8
   ```

5. Once all moves and upload checks are complete, have the issuing principal revoke the temporary scoped token. Confirm the revoked token is rejected using a read-only verification request, then remove its local file. Do not log the token or use a failed revocation as evidence it is inactive.

### Interruption and rollback

- The mover reads indexed, bounded pages and inserts idempotently. It compares ordered SHA-256 row digests and counts of all eight copied tables before atomically flipping the directory route and journal phase. Summary revisions are regenerated from shard data, not copied. The mover refreshes a stale destination device only if no other destination workspace uses it. A shared device with differing metadata fails verification; use a destination without the conflict or review a separate resolution preserving both associations.
- Before a successful flip, the source remains authoritative and the workspace stays moving if the lock was installed. After investigating the failure, retry the same `move-retain-source WORKSPACE DB TARGET`, or run `node cloudflare/scripts/shard-admin.mjs --team-approved-remote "$admin_cfg" unlock-workspace "$workspace_id"` to discard an incomplete target copy and restore an active route on `DB`. Rollback requires drained requests and does not restore legacy upload capability. Neither command deletes any source data. A successfully moved workspace is active on its destination and cannot be rolled back with `unlock-workspace`.
- The original DB retains all workspace data. The original tokens are not authoritative after the directory points elsewhere. Do not use old DB presence to select workspace routing.
- Before any flip or accepted health or billing writes on the new routing plane, rollback may return to the backed-up original release after verifying nothing was cut over and with Team approval. After a flip or accepted writes, **never roll back to a Worker that ignores the directory**. Roll forward, or restore verified backups with a reconciled shard-aware Worker after recovering all accepted changes, including billing notifications.
