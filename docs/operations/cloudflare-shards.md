# Hosted D1 sharding cutover

**Review only. No command in the production section may be run without explicit Team approval.** This checkout is not the production Worker source. See the [reconciliation gate](../../cloudflare/README.md#production-reconciliation-gate--do-not-deploy-this-checkout).

## What changes

`DIRECTORY` stores routing state, workspace → binding, token HMAC → workspace, and move journals. The hash is only a locator: the selected shard verifies kind, workspace and revocation, and still checks authorization in the same transaction as writes. The Worker registers a route before returning newly issued tokens; a failed/ambiguous issue may leave an inert directory entry but does not grant access. Do not retire the existing HMAC secret, rewrite opaque tokens, or change the public endpoint.

`DB` is the original `healthsync-hosted`, initially read-only through this Worker. Existing workspaces remain readable there without updating token-use timestamps or summary-cache state. They resume uploads on the destination once moved; merely deploying the new Worker **does not fix uploads for an unmoved legacy workspace**. Start with affected active workspaces, then move the remainder in batches. New workspaces provision on the smallest eligible shard below **8 GB** (D1 `size_after`), never on `DB` by default. The threshold reserves shard headroom; it is not a quota or a hard reservation. Alert before it is reached, stop assigning new workspaces to a pressured shard with `shards.provision=0`, and add bindings or rebalance before the physical D1 limit. Existing workspaces continue ingest on writable shards until that physical limit.

Health rows, syncs, devices, token records and tombstones stay together by workspace. Aggregates and reads keep the existing API; nothing is downsampled. A single workspace must fit on a D1 database, including indexes and write headroom. A workspace that outgrows an empty shard needs finer-grained partitioning; adding more workspace shards alone cannot solve that case. Size each candidate before moving it; if unknown, rehearse with its maximum expected synthetic volume.

## Local evidence

From the checkout:

```sh
npm ci --prefix web
npm --prefix cloudflare test
npm --prefix cloudflare run typecheck
npm --prefix cloudflare run dry-run
```

The local Miniflare rehearsal covers a legacy workspace and unrelated workspace sharing a device, a sealed original shard, capacity-aware placement, workspace-scoped writes, a multi-page copy, checksum rejection, restart after verified copy and after route flip, bounded source cleanup, tombstone replay and existing/rotated tokens. It does not access Cloudflare, validate production size/throughput, or validate the missing production billing integration.

## Production — Team approval required

### Release gates (before executing any command below)

1. Recover the deployed release source, including the actual `0005_paywall.sql`, entitlement schema/principal, the app-version gate and the existing analytics bindings. Port the routing changes onto that release. Identify every production D1 reader/writer (including scheduled jobs, billing/webhooks and the Supabase bridge). Reconcile which tables remain in the control plane, how billing checks key a routed workspace, how new shards get needed schema, and that deletion cannot change an entitlement. Verify the actual `0006` status; do not assume it was applied. The script accepts a legacy shard with no tombstone table only when it never accepted tombstones. An unknown schema, missed writer, unsupported row, or missing release source is a stop, not permission to improvise.
2. In an isolated synthetic environment, rehearse the reconciled release, the explicit write barrier and request drain for **every** writer, original/new client paths, reset/rotate, billing/version/usage and rollback. Confirm D1 service limits, filesystem/page headroom on each target and read/write costs with representative synthetic volumes. In the signed plan, name the owner, backed-up recovery procedure, maintenance window, drain evidence and destination for each affected workspace. Do not expose health rows, bearer values or token hashes in logs, tickets or PRs.
3. Require Team approval of this sequence and reviewed release artifacts. **The first production mutating command, after approval, is `"$wrangler" d1 create healthsync-directory --location enam` in account `1378ab230486e0367cbcb49a0f4cec1d`.** That command does not touch the current Worker or database. If account, placement requirement, or available shard capacity differs, stop and get the plan revised.

### Prepare empty resources (no change to existing D1 or live Worker)

Run from the reconciled release root, with authorized operator credentials, secret redaction and shell tracing off. Preserve the new binding names and paths in its `cloudflare/wrangler.jsonc`.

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

Record the three returned IDs in the release config, replacing the corresponding placeholders; verify `DB` still has ID `d66fac78-02c1-4012-9bfa-2f3e38644852`. Confirm resource names and account before continuing. Use the reconciled migrations/config, not the unreconciled repo version, including any required entitlement schema on new shards.

```sh
"$wrangler" d1 migrations apply DIRECTORY --config "$cfg" --remote
"$wrangler" d1 migrations apply SHARD_1 --config "$cfg" --remote
"$wrangler" d1 migrations apply SHARD_2 --config "$cfg" --remote
```

Create a mode-0600 operator JSON config at `$PWD/.healthsync-backups/shards-admin.json` (directory mode 0700). It must contain the same `account_id`, `compatibility_date` and exactly those four `d1_databases` entries (binding, name, real ID), with `"remote": true` on each. Use the pinned Wrangler; remote bindings start a Wrangler preview proxy. Do not set remote bindings in the release config. Run only one admin process at a time, on a trusted host; its process memory sees copied data. The CLI emits only table counts and state, not row values or digests.

### Freeze, route, move, activate

1. Using the reviewed **original release** config, put the current live Worker into maintenance: `"$wrangler" deploy --config "$original_cfg" --var MIGRATION_STATE:locked`. Verify production `/health` reports locked and synthetic API requests cannot read or mutate. Apply the reconciled barrier to other writers; wait for confirmed drain (deployment success by itself does not prove it). Obtain and verify recoverable backups/bookmarks for the original DB and any related billing state per the [hosted operations runbook](cloudflare-hosted.md). Do not run `0006` or `0007` on the full original DB as part of this initial cutover.
2. Bootstrap routing on the empty, locked directory and deploy the shard-aware Worker while the directory is still locked. Verify the deployed version, bindings, preserved secret, DNS/bridge and end-to-end locked response before touching any source workspace.

   ```sh
   admin_cfg="$PWD/.healthsync-backups/shards-admin.json"
   node cloudflare/scripts/shard-admin.mjs --team-approved-remote "$admin_cfg" bootstrap
   "$wrangler" deploy --config "$cfg" --var MIGRATION_STATE:active
   ```

3. Move the Team-approved first workspace to a shard with enough measured headroom (`SHARD_1` below), then open the directory. Do not start a queue of large moves inside the initial outage; schedule later batches. Start only the reconciled writers covered by the new routing/lock protocol. Verify `/health` and smoke-test both endpoints with synthetic workspaces/tokens; compare status, summaries, paginated reads and upload/replay. Monitor 5xx, ingest count and free headroom. Keep operation output and backups private.

   ```sh
   node cloudflare/scripts/shard-admin.mjs --team-approved-remote "$admin_cfg" move "$workspace_id" DB SHARD_1
   node cloudflare/scripts/shard-admin.mjs --team-approved-remote "$admin_cfg" unlock
   ```

4. For later moves, `node cloudflare/scripts/shard-admin.mjs --team-approved-remote "$admin_cfg" lock`, verify the global lock, suspend and drain all writers/drain API requests as above, then repeat `move WORKSPACE SOURCE TARGET` and `unlock`. Schedule maintenance according to measured copy time; the directory lock affects all routes. `DB` is not a destination. Leave legacy write/provision settings off unless Team separately approves restoring write service there after headroom, migration, and billing checks.

### Interruption and rollback

- The mover reads indexed, bounded pages and inserts idempotently. It compares ordered SHA-256 row digests and counts of all eight copied tables before atomically flipping the directory route and journal phase. Summary revisions are regenerated from shard data, not copied. The mover refreshes a stale destination device only if no other destination workspace uses it. A shared device with differing metadata fails verification; use a destination without the conflict or review a separate resolution preserving both associations.
- Retry exactly the same `move WORKSPACE SOURCE TARGET` while locked and drained. Before the flip, the source is authoritative and unchanged. If the target is full or mismatched, `abort WORKSPACE SOURCE TARGET` removes the partial workspace without touching source. Shared device registry rows are never deleted. After the flip, finish the recorded cleanup; never use `abort`. Post-flip cleanup can be retried in a later maintenance window if necessary; a `cleanup` journal does not block `unlock`.
- The original DB keeps workspace identities, device associations and tokens for reconciliation with unrecovered control-plane schema. Its migrated workspace's metrics, workouts, batches and tombstones are removed in bounded batches. Its stale tokens are not authoritative after the directory points elsewhere. Do not use old DB presence to select workspace routing. Do not assume a smaller database allocation after deletes: monitor actual D1 headroom.
- Before any flip or new-shard writes, rollback may return to the backed-up original release after verifying nothing was cut over and with Team approval. After a flip/deletion or accepted shard writes, **never roll back to a Worker that ignores the directory**. Keep routing locked and roll forward, or restore verified backups with a reconciled shard-aware Worker after recovering all accepted changes. A move to another writable shard uses the same verified-copy protocol.
