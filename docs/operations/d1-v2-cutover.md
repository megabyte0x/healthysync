# Moving the hosted shards to schema v2 (MEG-152)

**Every production step below needs Megabyte's yes first.** Nothing here has been run against Cloudflare. The plan and its cost reasoning are in [d1-scaling-and-v2-migration.md](d1-scaling-and-v2-migration.md).

## Status (December 29)

- `healthsync-shard-v2-1` exists (created December 28, 23:58 UTC, ENAM, empty). It is bound as `SHARD_V2_1` in `wrangler.jsonc`, but nothing routes to it yet.
- To put it in service, in this order: apply directory `0005` and the v2 schema, deploy `main`, then register the shard as the only one that takes new workspaces (month 1, steps 1 to 3 below). Existing workspaces stay where they are.
- Shard 1 moves first (it holds 7.0 GB and stops taking new workspaces at 8 GB), then shard 2 the month after.

## What is built

- **Schema:** [`cloudflare/migrations-v2/0001_v2.sql`](../../cloudflare/migrations-v2/0001_v2.sql) creates an empty v2 shard. Its small tables match v1. Its health tables use per-shard integer keys, lookup tables for names, microsecond timestamps and 16-byte HealthKit IDs. It also has read-only views with v1's exact columns.
- **Worker:** [`src/v2.ts`](../../cloudflare/src/v2.ts) and `src/store.ts` encode and decode at the D1 boundary, so the API is unchanged. Directory migration [`0005_shard_schema.sql`](../../cloudflare/directory/0005_shard_schema.sql) records each shard's `schema` and a `draining` flag. While a shard is draining, the Worker records each request on it so a move can wait for it.
- **Mover (kept off `main`):** the operator scripts that move data are not on `main`, so they never ship with the Worker. They are at commit `687e1ea5ef40` (`cloudflare/scripts/v2-migration.mjs`, run through `shard-admin.mjs`), in PR 69's history. Run them from a separate checkout of that commit (`git worktree add ../healthsync-movers 687e1ea5ef40`), with its own `npm ci`, and never merge them back:
  - It locks one workspace, waits for its requests to finish, fingerprints the source twice, and copies.
  - It verifies every row by decoding the copy in SQL and comparing a digest with the source, then flips the route.
  - It never changes the source. A rerun after an interruption writes nothing for rows already copied.
  - `move-to-v2-many` stops before a workspace that could pass the write budget you give it.
- **Tests:** `npm --prefix cloudflare test` runs the whole hosted API suite against a v1 shard and again against a v2 shard (48 of 48 pass on each), and `test/v2-codec.test.mjs` checks the codec. The mover's own tests (identical JSON on seven read routes before and after a move, resume, budget, drain and abort) live with it at `687e1ea5ef40`; run `npm test` there before each month's move.

## Before month 1

1. **Deploy from `main`.** Production runs `main`: version 946f3c48 since December 20, per MEG-149 and MEG-150, and dd4f8901 since the Dodo deploy on December 24 at 05:26 UTC. Versions 293da5fb (PR 53) and earlier no longer start, because the stub database they bind was deleted. The Dodo deploy applied directory migration `0004_dodo_license_redemption.sql` at 05:07 UTC, so v2 no longer waits on it. v2 adds `0005_shard_schema.sql`, which only adds two columns with defaults to `shards`. Confirm the live Worker version first, as [cloudflare-shards.md](cloudflare-shards.md) requires.
   - **If PR 68 (deploy on push to `main`) is merged, merging v2 is the deploy.** The workflow tests, applies pending migrations to `DIRECTORY`, `SHARD_1` and `SHARD_2` (here only directory `0005`), deploys and checks `/health`. So merge v2 only when you are ready to deploy it, watch the Action, then smoke-test. Until a v2 shard is registered, the new code behaves exactly like v1.
   - **If PR 68 is not merged,** merging changes nothing in Cloudflare. Deploy by hand: apply directory `0005`, then `wrangler deploy`.
   - Either order of PR 68 and v2 works. Merging PR 68 first lets its first run prove itself with nothing to apply.
2. **Read the dashboard** (Workers & Pages, then D1, then Metrics, and Billing):
   - The billing renewal day. Still unknown on December 24: the subscriptions endpoint refused the token, so read it in Billing.
   - Rows written so far this billing month. About 59M in calendar December, mostly the December 16 to 18 moves.
   - Rows written in a normal month without moves. About 0.2M to 0.9M a day since then, near 0.4M on average, so about 12M a month.
   - Storage per database.
   Normal months write about 12M rows, under the 20M limit, so two months is enough. Plan three (split SHARD_1 across months 2 and 3) only if that climbs past about 20M.
3. **Rehearse locally** with `npm --prefix cloudflare test`.

## Rows read

Checked in Workers Logs on December 24 (the `healthsync_capacity` line each request writes). `GET /api/agent/health-data` reads almost all rows: 639M of about 643M in the 24 hours to 06:20 UTC, over 3,270 calls. It has read 490M to 660M a day since at least December 18, before PR 61, so it is not new traffic; it follows the workspaces it reads. That is about 19B a month against 25B included.

The calls come in a burst a few minutes after every hour: one client pages through the whole history, each call a few seconds after the last. Each page costs about 1,000 to 3,000 rows more than the one before (up to about 513,000), because:

- each of the three lists pages with `OFFSET` and selects its page twice, so a page reads every row before it, twice;
- each page recomputes the summaries (about 19,000 to 68,000 rows, each with a lookup in `sync_batches`); the per-instance cache served 1,139 of the 3,270 calls;
- each page reads the catalog again, up to 5,000 rows from each of three tables.

v2 does not change this: it reads the same number of rows per request as v1 (606k against 604k in the tests). Two fixes would cut it by most of the way, in a separate change: page by cursor instead of `OFFSET`, and send the summaries and catalog only with the first page. Without a code change, the client could ask only for recent data with `from`. The moves themselves add only tens of millions of reads in all.

## Month 1: SHARD_2 (start on the renewal day)

Run the movers from the checkout of the mover commit, with the operator config described in [cloudflare-shards.md](cloudflare-shards.md) plus the new binding.

1. Create the v2 database and apply its schema by hand, before any change that binds it reaches `main`. Then add it to `cloudflare/wrangler.jsonc` as `SHARD_V2_1` with `"migrations_dir": "migrations-v2"`.

   ```sh
   "$wrangler" d1 create healthsync-shard-v2-1 --location enam
   "$wrangler" d1 migrations apply SHARD_V2_1 --config "$cfg" --remote
   "$wrangler" d1 migrations apply DIRECTORY --config "$cfg" --remote   # 0005, if not applied yet
   ```

   With PR 68 merged, put the binding and `SHARD_V2_1` in the workflow's migration loop (`for db in DIRECTORY SHARD_1 SHARD_2 SHARD_V2_1`) in the same pull request. Merging that pull request deploys the Worker with the binding, which is step 3.

2. Register the v2 shard, send new workspaces to it, and mark SHARD_2 as draining. New workspaces then never write v1 rows. While SHARD_2 drains, each request on it adds and removes one directory row, a few written rows per request, so drain it only while its moves run.

   ```sql
   INSERT INTO shards(binding,provision,writable,schema) VALUES ('SHARD_V2_1',1,1,2);
   UPDATE shards SET provision=0 WHERE binding IN ('SHARD_1','SHARD_2');
   UPDATE shards SET draining=1 WHERE binding='SHARD_2';
   ```

3. Deploy the Worker (with PR 68 merged, the merge in step 1 did this). Smoke-test a synthetic workspace: provision, upload, read and summaries.
4. List SHARD_2's workspaces into a plan file, one `WORKSPACE SHARD_V2_1` per line:

   ```sql
   SELECT workspace_id || ' SHARD_V2_1' FROM workspace_routes WHERE binding='SHARD_2';
   ```

5. Move them. Set the budget to 45,000,000 minus this month's rows written so far, minus the rest of the month's normal writes. SHARD_2 needs about 19M. If it stops at the budget, run it again on a later day of the same month.

   ```sh
   node cloudflare/scripts/shard-admin.mjs --team-approved-remote "$admin_cfg" \
       move-to-v2-many "$plan_file" "$budget"
   ```

6. Check that no route still points at SHARD_2, and let the moved workspaces sync for a few days.
7. Back up SHARD_2 to an encrypted offline file, then retire it. **Deleting the database cannot be undone.** It frees about 4 GB, so storage costs less this month than it would without the move. Never delete rows instead: a `DELETE` counts as written rows.

   ```sh
   "$wrangler" d1 export healthsync-shard-2 --remote --output "$backup_file"
   ```

   ```sql
   UPDATE shards SET draining=0,writable=0,provision=0 WHERE binding='SHARD_2';
   ```

   Then remove the SHARD_2 binding, deploy, and run `"$wrangler" d1 delete healthsync-shard-2`. With PR 68 merged, take `SHARD_2` out of the workflow's migration loop in the same pull request that removes the binding. Otherwise every later deploy stops at the migration step; production stays on the last good version, but nothing new ships.

## Month 2: SHARD_1

The same steps with SHARD_1: mark it draining, move its workspaces (about 23M to 27M writes by then), verify, back up and delete it. After that, both shards fit in one v2 database of about 2 GB, inside the 5 GB included.

## If something goes wrong

- **Before a workspace flips:** run `abort-v2 WORKSPACE`. The workspace stays on its source, and its partial copy is removed from the v2 shard. Removing the copy writes rows.
- **After a flip:** new uploads go only to v2. Flipping back would lose them, so roll forward. The source keeps its copy until you delete the database.
- **Worker rollback:** once any workspace is on a v2 shard, roll the Worker back only to a version that includes v2. An older version would read the v2 shard as v1 and fail for those workspaces. With PR 68 merged, a revert of the v2 merge on `main` would deploy such an older version, so never revert it once a workspace has moved; roll back in the Cloudflare dashboard to a v2-aware version instead.
- **Stop conditions:** a checksum mismatch, `Unconvertible row`, undrained requests or a route mismatch. Each stops the move with the workspace still served from its source.
