# Does Cloudflare scale for HealthSync, and how to reach schema v2 at no extra cost

Written December 21, 2026, for MEG-152. Nothing in production was read or changed. Prices and limits are from Cloudflare's [D1 pricing](https://developers.cloudflare.com/d1/platform/pricing/), [D1 limits](https://developers.cloudflare.com/d1/platform/limits/) and [Durable Objects pricing](https://developers.cloudflare.com/durable-objects/platform/pricing/) pages, [Neon's plans](https://neon.com/docs/introduction/billing-sample) and [Supabase's pricing](https://supabase.com/pricing), read on December 21, 2026.

## Verdict

**Stay on Cloudflare. No database outside Cloudflare is needed now, and probably not before about 5,000 to 10,000 active users.** The thing that does not scale is today's schema, not D1. Schema v2 cuts the D1 bill about 4× at every size below.

Past about 10,000 active users, D1 stays affordable (about $0.08 per user per month) but costs 3× to 5× more than managed Postgres, because D1 bills every index entry as a written row. That is the point to look again, not now. The repository already has a Postgres-compatible backend, so that route stays open.

## The numbers

Inputs, from the MEG-152 comments of December 19 and 21: SHARD_1 holds 4.59M rows for 109 devices, about 42,000 rows each, mostly history imported at signup. Both shards grow about 0.05 to 0.1 GB a day, about 375 new rows per device per day. Today's rows take about 1,050 bytes; v2 rows take about 200 bytes. Each new row is 5 billed writes, one for the table and one for each of 4 indexes, in both schemas.

Monthly cost after one year, per active device:

| Active devices | Rows | Current schema on D1 | Schema v2 on D1 | v2 shards (8 GB each) | Postgres (Neon) | Postgres (Supabase) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 200 (about today) | 36M | $29 | **$7** | 1 | $23 | $25 |
| 1,000 | 179M | $148 | **$34** | 5 | $56 | $35 |
| 10,000 | 1.8B | $1,922 | $782 | 45 | $253 | $137 |
| 100,000 | 18B | $19,663 | $8,259 | 447 | about $2,000 | about $1,000+ |

Postgres rows are modelled at 280 bytes with the same indexes, and compute running all day because devices sync around the clock. Postgres figures above 10,000 devices are rough. The D1 figures include the $5 Workers Paid plan.

## The case for leaving Cloudflare, taken seriously

1. **Writes are the cost at scale.** D1 bills $1 per million written rows past 50M a month, and every index entry counts. At 10,000 devices that is about $510 a month in writes alone. Postgres does not meter writes.
2. **10 GB per database is fixed.** Cloudflare says it "cannot be further increased". HealthSync must shard by workspace forever. Each new shard is a new binding and a Worker deploy. Queries across users are impossible.
3. **One query at a time per database.** A shard runs queries one by one. An uncached summary can scan up to 300,000 rows, and every other workspace on that shard waits behind it.
4. **1 TB per account by default.** It can be raised on request, not guaranteed. With today's schema that is about 5,000 device-years. With v2 it is about 28,000.
5. **Recovery is limited.** Time Travel covers 30 days. An export blocks the database while it runs.

## Why these don't win today

- **Cost:** at today's size, any managed Postgres costs more: Supabase Pro starts at $25 a month and Neon about $20 with compute running all day, against about $7 for D1 with v2.
- **Throughput:** at 10,000 devices, writes average about 43 rows a second across 45 shards, about 1 a second per shard. The one-at-a-time limit is far away. v2's smaller rows also make summary scans faster.
- **Shards:** about 5,000 shard bindings per Worker covers about 40 TB. The directory and mover that shard by workspace already work.
- **Operations:** no servers, connection pools, vacuuming or extra vendor. An outside database adds a network hop from the Worker, though the Worker already runs in `aws:us-east-1`.
- **Durable Objects (Option B)** store data for $0.20 instead of $0.75 per GB-month, but bill writes the same way, so they save little at any size and need a rewrite.

## When to look again

Any one of these:

- D1 costs more than about $300 a month.
- More than about 25 shards.
- Account storage near 800 GB.
- Summary latency rising because shards are busy.

Two cheap changes lower the write bill on D1 at any size: dropping an index saves 1 write per row (20%), and skipping uploads that change nothing saves the write for repeated daily summaries.

## Migration to v2 at no extra cost

**Zero extra cost looks possible.** It depends on one number I can't see: how many rows the app writes in a normal month. If normal uploads stay under about 20M writes a month, the plan below fits in the included 50M writes over two billing months, and storage costs less in every month than it does today. If normal uploads are higher, the same plan takes three months. A one-month rush is not possible without paying.

### What it costs

- **Writes:** copying 9.2M rows with 4 indexes is about 46M writes. Dropping the export index makes it about 37M.
- **Storage:** v2 needs about 2 GB in total. D1 bills storage as an average over the billing month. Deleting each old shard as soon as its copy is verified keeps every month below today's 8.8 to 9.8 GB, so storage never costs more than now. Afterwards it fits inside the 5 GB included and saves about $3.60 a month.
- **Reads, requests, new databases:** the copy reads each row about 4 times, about 37M reads against 25 billion included. Two new databases are free.

### What never to do

- Don't delete rows from the old shards. `DELETE` counts as written rows. Delete the whole database instead.
- Don't write to both schemas during the move. Move one workspace at a time with the existing lock, as the current mover does.
- Don't start in a billing month that already passed 50M writes. December's moves used about 57M.
- Don't use Workflows or other new paid features for the mover. The existing operator command line tool is enough.

### Steps

**0. Check, read only.** In the Cloudflare dashboard, find the billing renewal day, this month's written rows so far, and written rows over the last 30 days without moves. The plan depends on these.

**1. Build and rehearse, with no production change.** Schema v2 migrations, `store.ts` on integer keys with text IDs translated back on every read, a cursor that keeps today's tie order, and a mover that converts rows into v2. Rehearse locally with synthetic data and check the written-rows count it reports.

**2. Billing month 1, starting the day the included usage resets.**

1. Create one empty v2 database and deploy a Worker that routes each workspace to an old shard or the v2 database.
2. Move SHARD_2's workspaces (about 4.0 GB, about 3.8M rows, about 19M writes) one at a time, at most about 2M writes a day.
3. Before each move, the mover reads this month's written rows from Cloudflare's analytics API and stops at 45M.
4. After every SHARD_2 workspace is verified, export SHARD_2 to an encrypted offline backup and delete the database.

**3. Billing month 2.** Move SHARD_1 the same way (about 4.6M to 5.5M rows by then, about 23M to 27M writes), then export and delete it. If normal uploads are above about 20M a month, split SHARD_1 across months 2 and 3.

**Rollback.** Until an old shard is deleted, rolling a workspace back is one directory change. After deletion, restoring from the export would write rows again and could cost money, so keep each old shard until every workspace on it has synced normally on v2 for a few days, still within the same month.

Every production step above needs Megabyte's yes first.
