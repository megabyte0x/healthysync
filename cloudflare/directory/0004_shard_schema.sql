-- MEG-152: a shard is either schema 1 (migrations/) or schema 2 (migrations-v2/). The Worker
-- reads this per request, so v1 and v2 shards can serve workspaces side by side during moves.
ALTER TABLE shards ADD COLUMN schema INTEGER NOT NULL DEFAULT 1 CHECK (schema IN (1,2));
