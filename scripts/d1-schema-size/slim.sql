-- Candidate slim schema for MEG-152 Phase 1. Measurement only: not a migration.
-- Every per-row key is an integer chosen by the shard. Repeated strings live in dictionaries.
-- Timestamps are integer microseconds since the Unix epoch. HealthKit UUIDs are 16-byte blobs;
-- any other record or export ID keeps its text. Empty metadata ('{}') is stored as NULL.
-- A statement under a "-- index:NAME" line is created only when the variant keeps that index.
-- /*ties*/ becomes ", dev, rid" when the variant keeps tie keys in the time indexes.

CREATE TABLE workspaces (
    wk INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, created_at INTEGER NOT NULL, label TEXT
);
CREATE TABLE devices (
    dev INTEGER PRIMARY KEY, device_id TEXT NOT NULL UNIQUE, first_seen_at INTEGER NOT NULL,
    last_seen_at INTEGER NOT NULL, app_version TEXT
);
CREATE TABLE workspace_devices (
    wk INTEGER NOT NULL REFERENCES workspaces(wk) ON DELETE CASCADE,
    dev INTEGER NOT NULL REFERENCES devices(dev) ON DELETE CASCADE,
    created_at INTEGER NOT NULL, last_seen_at INTEGER NOT NULL, label TEXT,
    PRIMARY KEY (wk, dev)
) WITHOUT ROWID;
CREATE TABLE access_tokens (
    id TEXT PRIMARY KEY NOT NULL, wk INTEGER NOT NULL REFERENCES workspaces(wk) ON DELETE CASCADE,
    kind INTEGER NOT NULL, token_hash BLOB NOT NULL UNIQUE, created_at INTEGER NOT NULL,
    last_used_at INTEGER, revoked_at INTEGER
);
CREATE INDEX access_tokens_workspace ON access_tokens(wk);
CREATE TABLE strings (sid INTEGER PRIMARY KEY, value TEXT NOT NULL UNIQUE);
CREATE TABLE sources (
    src INTEGER PRIMARY KEY, name TEXT NOT NULL, bundle_id TEXT, UNIQUE (name, bundle_id)
);
CREATE TABLE sync_batches (
    batch INTEGER PRIMARY KEY, wk INTEGER NOT NULL REFERENCES workspaces(wk) ON DELETE CASCADE,
    export_id BLOB NOT NULL, dev INTEGER NOT NULL REFERENCES devices(dev) ON DELETE CASCADE,
    generated_at INTEGER NOT NULL, received_at INTEGER NOT NULL, schema_version INTEGER NOT NULL,
    timezone INTEGER NOT NULL, source INTEGER NOT NULL, date_range_start INTEGER NOT NULL,
    date_range_end INTEGER NOT NULL, metrics_count INTEGER NOT NULL,
    workouts_count INTEGER NOT NULL,
    UNIQUE (wk, export_id)
);
CREATE INDEX sync_batches_workspace_received ON sync_batches(wk, received_at DESC);
CREATE INDEX sync_batches_device_received ON sync_batches(dev, received_at);
CREATE TABLE health_metrics (
    row INTEGER PRIMARY KEY, wk INTEGER NOT NULL, dev INTEGER NOT NULL, rid BLOB NOT NULL,
    type INTEGER NOT NULL, value REAL NOT NULL, unit INTEGER NOT NULL, start_at INTEGER NOT NULL,
    duration INTEGER NOT NULL, src INTEGER NOT NULL, metadata TEXT,
    batch INTEGER NOT NULL REFERENCES sync_batches(batch) ON DELETE CASCADE
);
CREATE UNIQUE INDEX metrics_key ON health_metrics(wk, dev, rid);
CREATE INDEX metrics_workspace_type_start ON health_metrics(wk, type, start_at DESC/*ties*/);
-- index:workspace_start
CREATE INDEX metrics_workspace_start
    ON health_metrics(wk, start_at DESC/*ties*/);
-- index:batch
CREATE INDEX metrics_batch ON health_metrics(batch);
CREATE TABLE health_workouts (
    row INTEGER PRIMARY KEY, wk INTEGER NOT NULL, dev INTEGER NOT NULL, rid BLOB NOT NULL,
    activity INTEGER NOT NULL, start_at INTEGER NOT NULL, duration INTEGER NOT NULL,
    duration_seconds REAL NOT NULL, total_energy_kcal REAL, active_energy_kcal REAL,
    distance_meters REAL, src INTEGER NOT NULL, metadata TEXT,
    batch INTEGER NOT NULL REFERENCES sync_batches(batch) ON DELETE CASCADE
);
CREATE UNIQUE INDEX workouts_key ON health_workouts(wk, dev, rid);
CREATE INDEX workouts_workspace_activity_start
    ON health_workouts(wk, activity, start_at DESC/*ties*/);
-- index:workspace_start
CREATE INDEX workouts_workspace_start
    ON health_workouts(wk, start_at DESC/*ties*/);
-- index:batch
CREATE INDEX workouts_batch ON health_workouts(batch);
CREATE TABLE ingest_deletions (
    wk INTEGER NOT NULL, dev INTEGER NOT NULL, kind INTEGER NOT NULL, rid BLOB NOT NULL,
    permanent INTEGER NOT NULL, generated_at INTEGER NOT NULL, recreate_batch INTEGER,
    PRIMARY KEY (wk, dev, kind, rid)
) WITHOUT ROWID;
