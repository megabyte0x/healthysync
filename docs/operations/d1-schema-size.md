# D1 schema size measurement (MEG-152 Phase 1)

Measured on December 19, 2026. Nothing in production was read or changed.

## Result

A slimmer schema with the **same indexes** stores the same health rows in **4.5× to 5.0× less space**. Dropping only the export index raises that to **4.7× to 5.3×**. Both clear the 3× bar, so the measurement points to **Option A: stay on D1 and add shards automatically**.

| Schema | Bytes per health row, as written | Saving | Bytes per row, packed | Saving |
| --- | ---: | ---: | ---: | ---: |
| Current (migrations 0001–0007) | 1,241 | 1.00× | 973 | 1.00× |
| Slim, same indexes | 276 | **4.49×** | 196 | **4.97×** |
| Slim, no export index | 264 | **4.71×** | 185 | **5.27×** |
| Slim, two indexes only | 149 | 8.32× | 128 | 7.62× |

"As written" is the file after rows arrive in upload order, interleaved across workspaces, as on a shard that takes live uploads. "Packed" is the same file after `VACUUM`. The two shards were filled by the mover, which copies each workspace in key order, so today's shards are probably closer to the packed column. The earlier estimate of about 1 KB per row on the live shards matches the packed current figure of 973 bytes.

## The one thing to check on real data

Metadata is the only large column a schema change cannot shrink. This copy averages 16 bytes of metadata per row (`{}` for most samples, a motion context on heart rate). With **300 more bytes per row**, the same-indexes saving falls to **2.5× to 2.6×**, below the bar:

| Schema, +300 B metadata per row | As written | Saving | Packed | Saving |
| --- | ---: | ---: | ---: | ---: |
| Current | 1,676 | 1.00× | 1,375 | 1.00× |
| Slim, same indexes | 635 | 2.64× | 556 | 2.47× |
| Slim, no export index | 622 | 2.69× | 545 | 2.52× |
| Slim, two indexes only | 510 | 3.28× | 487 | 2.82× |

The break-even is about **200 bytes of metadata per row on average**. Above that, Option B is the better fit. The 1 KB per row seen on the live shards suggests metadata is small, but that figure was an estimate. One read-only query on a sample of each shard settles it. It reads 100,000 rows and changes nothing:

```sql
SELECT count(*) AS rows, avg(length(CAST(metadata AS BLOB))) AS metadata_bytes
FROM (SELECT metadata FROM health_metrics LIMIT 100000);
```

## Where today's bytes go

Per health row, current schema, as written:

| Object | Bytes | Share |
| --- | ---: | ---: |
| `health_metrics` table | 373 | 30% |
| `metrics_workspace_type_start` index | 342 | 28% |
| `metrics_workspace_start` index | 247 | 20% |
| Primary key index `(workspace_id, device_id, id)` | 160 | 13% |
| `metrics_export` index | 111 | 9% |

Indexes take 70% of the space. Each index entry repeats the 46-character workspace ID, the 36-character device ID, the 46-character record ID and a 27-character timestamp, and the time indexes are about half empty because new rows land in the middle of each workspace's key range.

## Method

[`scripts/d1_schema_size.py`](../../scripts/d1_schema_size.py) builds a local SQLite copy and measures every table and index with SQLite's `dbstat` table. D1 is SQLite with 4 KB pages, so the bytes on disk are the same bytes a shard counts.

- **Data:** 2,988,147 metric rows, 677 workouts, 33,037 upload batches, 1,604 deletion records across 9 workspaces, built with the shipped migrations and the app's real formats: `wk_` workspace IDs, upper-case UUID device and export IDs, `healthkit:<UUID>` record IDs, daily aggregate IDs, microsecond timestamps, the app's type names and units, Apple Watch and iPhone sources. Each workspace backfills history in 100-record batches at signup, then syncs every few hours. Uploads from all workspaces interleave in time.
- **Why synthetic:** this environment has no Cloudflare access, and the task allowed only a copy. The script also takes a real copy: `--copy PATH` measures any SQLite file in the current schema, for example a `wrangler d1 export` of a restored copy loaded with `sqlite3`, opened read-only.
- **Slim schema** ([`scripts/d1-schema-size/slim.sql`](../../scripts/d1-schema-size/slim.sql)):
  - Integer surrogate keys for workspaces, devices and upload batches, assigned per shard.
  - Type, unit, activity, time zone and source names stored once in lookup tables.
  - Timestamps as integer microseconds, and `end_at` as a duration.
  - `healthkit:<UUID>` record IDs and UUID export IDs as 16-byte blobs. Any other ID keeps its text, so the mapping is reversible.
  - Empty metadata stored as `NULL`.
- **Same indexes** keeps all four indexes per health table, including the device and record ID at the end of the time indexes, so paging and tie order work as today. The copier checks that every table holds the same number of rows.
- **No export index** drops the `(workspace, export)` index. It only serves deleting a batch's rows when the batch row is deleted. The mover's cleanup would delete health rows before their batches.
- **Two indexes only** also drops the workspace-wide time index and the tie keys. Listing all types in time order would then merge per-type ranges in the Worker. Treat it as an upper bound, not a plan.

Rerun with:

```sh
python3 scripts/d1_schema_size.py --synthetic 3000000 --out /tmp/d1-size
python3 scripts/d1_schema_size.py --synthetic 1000000 --metadata-pad 300 --seed 153 --out /tmp/d1-pad
python3 scripts/d1_schema_size.py --copy /path/to/shard-copy.sqlite --out /tmp/d1-real
```

## What Option A would still need

- **Capacity:** at 185 to 276 bytes per row, one 10 GB shard holds roughly 35 to 50 million health rows. Both shards together hold roughly 9 million today.
- **Single large workspaces:** a heavy user at 1,500 samples a day for 3 years is about 1.6 million rows, or 0.3 to 0.5 GB slim. That fits a shard with room to spare.
- **Phase 2 work:** the schema v2 migration, ID and timestamp encoding in `store.ts`, cursor encoding for integer keys, and the mover writing into the new schema. Lookup tables are per shard, so the mover maps workspace, device, batch and name keys on each copy.
