-- MEG-152: a shard is either schema 1 (migrations/) or schema 2 (migrations-v2/). The Worker
-- reads this per request, so v1 and v2 shards can serve workspaces side by side during moves.
ALTER TABLE shards ADD COLUMN schema INTEGER NOT NULL DEFAULT 1 CHECK (schema IN (1,2));
-- While a v1 shard's workspaces move to v2, the Worker records each request on it, so that the
-- mover can wait until a locked workspace has no request in flight.
ALTER TABLE shards ADD COLUMN draining INTEGER NOT NULL DEFAULT 0 CHECK (draining IN (0,1));
