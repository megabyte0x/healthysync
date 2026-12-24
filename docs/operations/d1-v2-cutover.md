# Moving the hosted shards to schema v2 (MEG-152)

**Every production step below needs Megabyte's yes first.** Nothing here has been run against Cloudflare. The plan and its cost reasoning are in [d1-scaling-and-v2-migration.md](d1-scaling-and-v2-migration.md).

## What is built

- **Schema:** [`cloudflare/migrations-v2/0001_v2.sql`](../../cloudflare/migrations-v2/0001_v2.sql) creates an empty v2 shard. Its small tables match v1. Its health tables use per-shard integer keys, lookup tables for names, microsecond timestamps and 16-byte HealthKit IDs. It also has read-only views with v1's exact columns.
- **Worker:** [`src/v2.ts`](../../cloudflare/src/v2.ts) and `src/store.ts` encode and decode at the D1 boundary, so the API is unchanged. Directory migration [`0005_shard_schema.sql`](../../cloudflare/directory/0005_shard_schema.sql) records each shard's `schema` and a `draining` flag. While a shard is draining, the Worker records each request on it so a move can wait for it.
- **Mover:** [`scripts/v2-migration.mjs`](../../cloudflare/scripts/v2-migration.mjs), run through `shard-admin.mjs`:
  - It locks one workspace, waits for its requests to finish, fingerprints the source twice, and copies.
  - It verifies every row by decoding the copy in SQL and comparing a digest with the source, then flips the route.
  - It never changes the source. A rerun after an interruption writes nothing for rows already copied.
  - `move-to-v2-many` stops before a workspace that could pass the write budget you give it.
- **Tests:** `npm --prefix cloudflare test` runs the whole hosted API suite against a v1 shard and again against a v2 shard (48 of 48 pass on each). `test/v2-migration.test.mjs` moves workspaces and checks that seven read routes, summaries included, return identical JSON before and after.

## Before month 1

1. **Deploy from `main`, after the Dodo deploy.** Production runs `main`: version 946f3c48 since December 20, per MEG-149 and MEG-150. Versions 293da5fb (PR 53) and earlier no longer start, because the stub database they bind was deleted. Merge the v2 branch into `main` only after PR 60's Dodo checkout has been deployed and checked on its own. Each change can then be watched and rolled back separately. The Dodo deploy applies directory migration `0004_dodo_license_redemption.sql`; v2 adds `0005_shard_schema.sql`, and the two don't touch the same tables. Confirm the live Worker version first, as [cloudflare-shards.md](cloudflare-shards.md) requires.
2. **Read the dashboard** (Workers & Pages, then D1, then Metrics, and Billing):
   - The billing renewal day.
   - Rows written so far this billing month.
   - Rows written in a normal month without moves.
   - Storage per database.
   If normal months write more than about 20M rows, plan three months instead of two (split SHARD_1 across months 2 and 3).
3. **Rehearse locally** with `npm --prefix cloudflare test`.

## Month 1: SHARD_2 (start on the renewal day)

Run from the reviewed release, with the operator config described in [cloudflare-shards.md](cloudflare-shards.md) plus the new binding.

1. Create the v2 database. Add it to `cloudflare/wrangler.jsonc` as `SHARD_V2_1` with `"migrations_dir": "migrations-v2"`.

   ```sh
   "$wrangler" d1 create healthsync-shard-v2-1 --location enam
   "$wrangler" d1 migrations apply SHARD_V2_1 --config "$cfg" --remote
   "$wrangler" d1 migrations apply DIRECTORY --config "$cfg" --remote   # applies 0005 only
   ```

2. Register the v2 shard, send new workspaces to it, and mark SHARD_2 as draining. New workspaces then never write v1 rows. While SHARD_2 drains, each request on it adds and removes one directory row, a few written rows per request, so drain it only while its moves run.

   ```sql
   INSERT INTO shards(binding,provision,writable,schema) VALUES ('SHARD_V2_1',1,1,2);
   UPDATE shards SET provision=0 WHERE binding IN ('SHARD_1','SHARD_2');
   UPDATE shards SET draining=1 WHERE binding='SHARD_2';
   ```

3. Deploy the Worker. Smoke-test a synthetic workspace: provision, upload, read and summaries.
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

   Then remove the SHARD_2 binding, deploy, and run `"$wrangler" d1 delete healthsync-shard-2`.

## Month 2: SHARD_1

The same steps with SHARD_1: mark it draining, move its workspaces (about 23M to 27M writes by then), verify, back up and delete it. After that, both shards fit in one v2 database of about 2 GB, inside the 5 GB included.

## If something goes wrong

- **Before a workspace flips:** run `abort-v2 WORKSPACE`. The workspace stays on its source, and its partial copy is removed from the v2 shard. Removing the copy writes rows.
- **After a flip:** new uploads go only to v2. Flipping back would lose them, so roll forward. The source keeps its copy until you delete the database.
- **Worker rollback:** once any workspace is on a v2 shard, roll the Worker back only to a version that includes v2. An older version would read the v2 shard as v1 and fail for those workspaces.
- **Stop conditions:** a checksum mismatch, `Unconvertible row`, undrained requests or a route mismatch. Each stops the move with the workspace still served from its source.
