-- Schema v2 for new hosted shards (MEG-152). A v2 shard is created empty and filled only by
-- the Worker and the v1-to-v2 mover; v1 shards keep migrations/ and are never altered.
--
-- Small tables keep v1's text columns, so authentication, tokens, devices, batches and
-- tombstones behave exactly as on v1. The two health tables, which hold almost every byte,
-- store per-shard integer keys instead of repeated text:
-- - wk, dev and batch point at workspaces, devices and sync_batches.
-- - type, unit and activity_type point at strings; src points at sources.
-- - start_at and end_at are integer microseconds since the Unix epoch.
-- - rid is a 16-byte blob for an upper-case healthkit:<UUID>, 17 bytes (0x01 first) for a
--   lower-case one, and the original text for any other ID, so every ID round-trips exactly.
-- - Empty metadata ('{}') is stored as NULL.

CREATE TABLE workspaces (wk INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, created_at TEXT NOT NULL, label TEXT);
CREATE TABLE devices (dev INTEGER PRIMARY KEY, device_id TEXT NOT NULL UNIQUE, first_seen_at TEXT NOT NULL, last_seen_at TEXT NOT NULL, app_version TEXT);
CREATE TABLE workspace_devices (workspace_id TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE, device_id TEXT NOT NULL REFERENCES devices(device_id) ON DELETE CASCADE, created_at TEXT NOT NULL, last_seen_at TEXT NOT NULL, label TEXT, PRIMARY KEY(workspace_id,device_id));
CREATE TABLE access_tokens (id TEXT PRIMARY KEY NOT NULL, workspace_id TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE, kind TEXT NOT NULL CHECK(kind IN ('ingest','agent_read')), token_hash TEXT NOT NULL UNIQUE, created_at TEXT NOT NULL, last_used_at TEXT, revoked_at TEXT);
CREATE INDEX access_tokens_workspace ON access_tokens(workspace_id);
CREATE TABLE sync_batches (batch INTEGER PRIMARY KEY, workspace_id TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE, export_id TEXT NOT NULL, device_id TEXT NOT NULL REFERENCES devices(device_id) ON DELETE CASCADE, generated_at TEXT NOT NULL, received_at TEXT NOT NULL, schema_version INTEGER NOT NULL, timezone TEXT NOT NULL, source TEXT NOT NULL, date_range_start TEXT NOT NULL, date_range_end TEXT NOT NULL CHECK(date_range_end >= date_range_start), metrics_count INTEGER NOT NULL CHECK(metrics_count >= 0), workouts_count INTEGER NOT NULL CHECK(workouts_count >= 0), UNIQUE(workspace_id,export_id));
CREATE INDEX sync_batches_workspace_received ON sync_batches(workspace_id,received_at DESC,export_id);
CREATE INDEX sync_batches_device_received ON sync_batches(device_id,received_at);
CREATE TABLE strings (sid INTEGER PRIMARY KEY, value TEXT NOT NULL UNIQUE);
CREATE TABLE sources (
    src INTEGER PRIMARY KEY, name TEXT NOT NULL, has_bundle INTEGER NOT NULL CHECK (has_bundle IN (0,1)),
    bundle_id TEXT NOT NULL, UNIQUE (name, has_bundle, bundle_id)
);
CREATE TABLE health_metrics (
    row INTEGER PRIMARY KEY,
    wk INTEGER NOT NULL REFERENCES workspaces(wk) ON DELETE CASCADE,
    dev INTEGER NOT NULL REFERENCES devices(dev) ON DELETE CASCADE,
    rid BLOB NOT NULL,
    type INTEGER NOT NULL,
    value REAL NOT NULL,
    unit INTEGER NOT NULL,
    start_at INTEGER NOT NULL,
    end_at INTEGER NOT NULL CHECK (end_at >= start_at),
    src INTEGER NOT NULL,
    metadata TEXT,
    batch INTEGER NOT NULL REFERENCES sync_batches(batch) ON DELETE CASCADE
);
CREATE UNIQUE INDEX metrics_key ON health_metrics(wk,dev,rid);
CREATE INDEX metrics_workspace_type_start ON health_metrics(wk,type,start_at DESC);
CREATE INDEX metrics_workspace_start ON health_metrics(wk,start_at DESC);
CREATE INDEX metrics_batch ON health_metrics(batch);
CREATE TABLE health_workouts (
    row INTEGER PRIMARY KEY,
    wk INTEGER NOT NULL REFERENCES workspaces(wk) ON DELETE CASCADE,
    dev INTEGER NOT NULL REFERENCES devices(dev) ON DELETE CASCADE,
    rid BLOB NOT NULL,
    activity_type INTEGER NOT NULL,
    start_at INTEGER NOT NULL,
    end_at INTEGER NOT NULL CHECK (end_at >= start_at),
    duration_seconds REAL NOT NULL CHECK (duration_seconds >= 0),
    total_energy_kcal REAL CHECK (total_energy_kcal IS NULL OR total_energy_kcal >= 0),
    active_energy_kcal REAL CHECK (active_energy_kcal IS NULL OR active_energy_kcal >= 0),
    distance_meters REAL CHECK (distance_meters IS NULL OR distance_meters >= 0),
    src INTEGER NOT NULL,
    metadata TEXT,
    batch INTEGER NOT NULL REFERENCES sync_batches(batch) ON DELETE CASCADE
);
CREATE UNIQUE INDEX workouts_key ON health_workouts(wk,dev,rid);
CREATE INDEX workouts_workspace_activity_start ON health_workouts(wk,activity_type,start_at DESC);
CREATE INDEX workouts_workspace_start ON health_workouts(wk,start_at DESC);
CREATE INDEX workouts_batch ON health_workouts(batch);
CREATE TRIGGER devices_postgres_values_insert BEFORE INSERT ON devices BEGIN SELECT CASE WHEN length(NEW."device_id")>128 OR length(NEW."app_version")>64 OR instr(NEW."device_id",char(0))>0 OR instr(NEW."first_seen_at",char(0))>0 OR instr(NEW."last_seen_at",char(0))>0 OR instr(NEW."app_version",char(0))>0 THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER devices_postgres_values_update BEFORE UPDATE ON devices BEGIN SELECT CASE WHEN length(NEW."device_id")>128 OR length(NEW."app_version")>64 OR instr(NEW."device_id",char(0))>0 OR instr(NEW."first_seen_at",char(0))>0 OR instr(NEW."last_seen_at",char(0))>0 OR instr(NEW."app_version",char(0))>0 THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER workspaces_postgres_values_insert BEFORE INSERT ON workspaces BEGIN SELECT CASE WHEN length(NEW."id")>64 OR length(NEW."label")>128 OR instr(NEW."id",char(0))>0 OR instr(NEW."created_at",char(0))>0 OR instr(NEW."label",char(0))>0 THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER workspaces_postgres_values_update BEFORE UPDATE ON workspaces BEGIN SELECT CASE WHEN length(NEW."id")>64 OR length(NEW."label")>128 OR instr(NEW."id",char(0))>0 OR instr(NEW."created_at",char(0))>0 OR instr(NEW."label",char(0))>0 THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER workspace_devices_postgres_values_insert BEFORE INSERT ON workspace_devices BEGIN SELECT CASE WHEN length(NEW."workspace_id")>64 OR length(NEW."device_id")>128 OR length(NEW."label")>128 OR instr(NEW."workspace_id",char(0))>0 OR instr(NEW."device_id",char(0))>0 OR instr(NEW."created_at",char(0))>0 OR instr(NEW."last_seen_at",char(0))>0 OR instr(NEW."label",char(0))>0 THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER workspace_devices_postgres_values_update BEFORE UPDATE ON workspace_devices BEGIN SELECT CASE WHEN length(NEW."workspace_id")>64 OR length(NEW."device_id")>128 OR length(NEW."label")>128 OR instr(NEW."workspace_id",char(0))>0 OR instr(NEW."device_id",char(0))>0 OR instr(NEW."created_at",char(0))>0 OR instr(NEW."last_seen_at",char(0))>0 OR instr(NEW."label",char(0))>0 THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER access_tokens_postgres_values_insert BEFORE INSERT ON access_tokens BEGIN SELECT CASE WHEN length(NEW."id")>64 OR length(NEW."workspace_id")>64 OR length(NEW."kind")>32 OR length(NEW."token_hash")>64 OR instr(NEW."id",char(0))>0 OR instr(NEW."workspace_id",char(0))>0 OR instr(NEW."kind",char(0))>0 OR instr(NEW."token_hash",char(0))>0 OR instr(NEW."created_at",char(0))>0 OR instr(NEW."last_used_at",char(0))>0 OR instr(NEW."revoked_at",char(0))>0 THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER access_tokens_postgres_values_update BEFORE UPDATE ON access_tokens BEGIN SELECT CASE WHEN length(NEW."id")>64 OR length(NEW."workspace_id")>64 OR length(NEW."kind")>32 OR length(NEW."token_hash")>64 OR instr(NEW."id",char(0))>0 OR instr(NEW."workspace_id",char(0))>0 OR instr(NEW."kind",char(0))>0 OR instr(NEW."token_hash",char(0))>0 OR instr(NEW."created_at",char(0))>0 OR instr(NEW."last_used_at",char(0))>0 OR instr(NEW."revoked_at",char(0))>0 THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER sync_batches_postgres_values_insert BEFORE INSERT ON sync_batches BEGIN SELECT CASE WHEN length(NEW."workspace_id")>64 OR length(NEW."export_id")>36 OR length(NEW."device_id")>128 OR length(NEW."timezone")>128 OR length(NEW."source")>64 OR instr(NEW."workspace_id",char(0))>0 OR instr(NEW."export_id",char(0))>0 OR instr(NEW."device_id",char(0))>0 OR instr(NEW."generated_at",char(0))>0 OR instr(NEW."received_at",char(0))>0 OR instr(NEW."timezone",char(0))>0 OR instr(NEW."source",char(0))>0 OR instr(NEW."date_range_start",char(0))>0 OR instr(NEW."date_range_end",char(0))>0 THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER sync_batches_postgres_values_update BEFORE UPDATE ON sync_batches BEGIN SELECT CASE WHEN length(NEW."workspace_id")>64 OR length(NEW."export_id")>36 OR length(NEW."device_id")>128 OR length(NEW."timezone")>128 OR length(NEW."source")>64 OR instr(NEW."workspace_id",char(0))>0 OR instr(NEW."export_id",char(0))>0 OR instr(NEW."device_id",char(0))>0 OR instr(NEW."generated_at",char(0))>0 OR instr(NEW."received_at",char(0))>0 OR instr(NEW."timezone",char(0))>0 OR instr(NEW."source",char(0))>0 OR instr(NEW."date_range_start",char(0))>0 OR instr(NEW."date_range_end",char(0))>0 THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER sync_batches_postgres_integers_insert BEFORE INSERT ON sync_batches BEGIN SELECT CASE WHEN typeof(NEW.schema_version) != 'integer' OR NEW.schema_version < -2147483648 OR NEW.schema_version > 2147483647 OR typeof(NEW.metrics_count) != 'integer' OR NEW.metrics_count < -2147483648 OR NEW.metrics_count > 2147483647 OR typeof(NEW.workouts_count) != 'integer' OR NEW.workouts_count < -2147483648 OR NEW.workouts_count > 2147483647 THEN RAISE(ABORT,'postgres integer guard') END; END;
CREATE TRIGGER sync_batches_postgres_integers_update BEFORE UPDATE ON sync_batches BEGIN SELECT CASE WHEN typeof(NEW.schema_version) != 'integer' OR NEW.schema_version < -2147483648 OR NEW.schema_version > 2147483647 OR typeof(NEW.metrics_count) != 'integer' OR NEW.metrics_count < -2147483648 OR NEW.metrics_count > 2147483647 OR typeof(NEW.workouts_count) != 'integer' OR NEW.workouts_count < -2147483648 OR NEW.workouts_count > 2147483647 THEN RAISE(ABORT,'postgres integer guard') END; END;
CREATE TRIGGER health_metrics_v2_values_insert BEFORE INSERT ON health_metrics BEGIN SELECT CASE WHEN typeof(NEW.rid) NOT IN ('text','blob') OR (typeof(NEW.rid)='text' AND (length(NEW.rid)>256 OR instr(NEW.rid,char(0))>0)) OR typeof(NEW.start_at)!='integer' OR typeof(NEW.end_at)!='integer' OR instr(NEW.metadata,char(0))>0 OR NEW.metadata='{}' THEN RAISE(ABORT,'postgres value guard') END; SELECT CASE WHEN NEW.metadata IS NOT NULL AND NOT json_valid(NEW.metadata) THEN RAISE(ABORT,'postgres value guard') END; SELECT CASE WHEN NEW.metadata IS NOT NULL AND EXISTS(SELECT 1 FROM json_tree(NEW.metadata) WHERE instr(key,char(0))>0 OR (type='text' AND instr(atom,char(0))>0)) THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER health_metrics_v2_values_update BEFORE UPDATE ON health_metrics BEGIN SELECT CASE WHEN typeof(NEW.rid) NOT IN ('text','blob') OR (typeof(NEW.rid)='text' AND (length(NEW.rid)>256 OR instr(NEW.rid,char(0))>0)) OR typeof(NEW.start_at)!='integer' OR typeof(NEW.end_at)!='integer' OR instr(NEW.metadata,char(0))>0 OR NEW.metadata='{}' THEN RAISE(ABORT,'postgres value guard') END; SELECT CASE WHEN NEW.metadata IS NOT NULL AND NOT json_valid(NEW.metadata) THEN RAISE(ABORT,'postgres value guard') END; SELECT CASE WHEN NEW.metadata IS NOT NULL AND EXISTS(SELECT 1 FROM json_tree(NEW.metadata) WHERE instr(key,char(0))>0 OR (type='text' AND instr(atom,char(0))>0)) THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER health_workouts_v2_values_insert BEFORE INSERT ON health_workouts BEGIN SELECT CASE WHEN typeof(NEW.rid) NOT IN ('text','blob') OR (typeof(NEW.rid)='text' AND (length(NEW.rid)>256 OR instr(NEW.rid,char(0))>0)) OR typeof(NEW.start_at)!='integer' OR typeof(NEW.end_at)!='integer' OR instr(NEW.metadata,char(0))>0 OR NEW.metadata='{}' THEN RAISE(ABORT,'postgres value guard') END; SELECT CASE WHEN NEW.metadata IS NOT NULL AND NOT json_valid(NEW.metadata) THEN RAISE(ABORT,'postgres value guard') END; SELECT CASE WHEN NEW.metadata IS NOT NULL AND EXISTS(SELECT 1 FROM json_tree(NEW.metadata) WHERE instr(key,char(0))>0 OR (type='text' AND instr(atom,char(0))>0)) THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER health_workouts_v2_values_update BEFORE UPDATE ON health_workouts BEGIN SELECT CASE WHEN typeof(NEW.rid) NOT IN ('text','blob') OR (typeof(NEW.rid)='text' AND (length(NEW.rid)>256 OR instr(NEW.rid,char(0))>0)) OR typeof(NEW.start_at)!='integer' OR typeof(NEW.end_at)!='integer' OR instr(NEW.metadata,char(0))>0 OR NEW.metadata='{}' THEN RAISE(ABORT,'postgres value guard') END; SELECT CASE WHEN NEW.metadata IS NOT NULL AND NOT json_valid(NEW.metadata) THEN RAISE(ABORT,'postgres value guard') END; SELECT CASE WHEN NEW.metadata IS NOT NULL AND EXISTS(SELECT 1 FROM json_tree(NEW.metadata) WHERE instr(key,char(0))>0 OR (type='text' AND instr(atom,char(0))>0)) THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER strings_values_insert BEFORE INSERT ON strings BEGIN SELECT CASE WHEN length(NEW.value)>128 OR instr(NEW.value,char(0))>0 THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TRIGGER sources_values_insert BEFORE INSERT ON sources BEGIN SELECT CASE WHEN length(NEW.name)>256 OR length(NEW.bundle_id)>256 OR instr(NEW.name,char(0))>0 OR instr(NEW.bundle_id,char(0))>0 THEN RAISE(ABORT,'postgres value guard') END; END;
CREATE TABLE workspace_summary_revisions ( workspace_id TEXT PRIMARY KEY NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE, revision TEXT NOT NULL DEFAULT (lower(hex(randomblob(16)))), dirty INTEGER NOT NULL DEFAULT 1 CHECK(dirty IN (0,1)) );
CREATE TRIGGER summary_revision_workspace_insert AFTER INSERT ON workspaces BEGIN INSERT INTO workspace_summary_revisions(workspace_id) VALUES(NEW.id); END;
CREATE TRIGGER summary_revision_device_insert AFTER INSERT ON workspace_devices BEGIN UPDATE workspace_summary_revisions SET revision=lower(hex(randomblob(16))),dirty=1 WHERE workspace_id=NEW.workspace_id AND dirty=0; END;
CREATE TRIGGER summary_revision_device_update AFTER UPDATE ON workspace_devices BEGIN UPDATE workspace_summary_revisions SET revision=lower(hex(randomblob(16))),dirty=1 WHERE workspace_id IN (OLD.workspace_id,NEW.workspace_id) AND dirty=0; END;
CREATE TRIGGER summary_revision_metrics_insert AFTER INSERT ON health_metrics BEGIN UPDATE workspace_summary_revisions SET revision=lower(hex(randomblob(16))),dirty=1 WHERE workspace_id=(SELECT id FROM workspaces WHERE wk=NEW.wk) AND dirty=0; END;
CREATE TRIGGER summary_revision_metrics_update AFTER UPDATE ON health_metrics BEGIN UPDATE workspace_summary_revisions SET revision=lower(hex(randomblob(16))),dirty=1 WHERE workspace_id IN (SELECT id FROM workspaces WHERE wk IN (OLD.wk,NEW.wk)) AND dirty=0; END;
CREATE TRIGGER summary_revision_metrics_delete AFTER DELETE ON health_metrics BEGIN UPDATE workspace_summary_revisions SET revision=lower(hex(randomblob(16))),dirty=1 WHERE workspace_id=(SELECT id FROM workspaces WHERE wk=OLD.wk) AND dirty=0; END;
CREATE TRIGGER summary_revision_workouts_insert AFTER INSERT ON health_workouts BEGIN UPDATE workspace_summary_revisions SET revision=lower(hex(randomblob(16))),dirty=1 WHERE workspace_id=(SELECT id FROM workspaces WHERE wk=NEW.wk) AND dirty=0; END;
CREATE TRIGGER summary_revision_workouts_update AFTER UPDATE ON health_workouts BEGIN UPDATE workspace_summary_revisions SET revision=lower(hex(randomblob(16))),dirty=1 WHERE workspace_id IN (SELECT id FROM workspaces WHERE wk IN (OLD.wk,NEW.wk)) AND dirty=0; END;
CREATE TRIGGER summary_revision_workouts_delete AFTER DELETE ON health_workouts BEGIN UPDATE workspace_summary_revisions SET revision=lower(hex(randomblob(16))),dirty=1 WHERE workspace_id=(SELECT id FROM workspaces WHERE wk=OLD.wk) AND dirty=0; END;
CREATE TRIGGER summary_revision_syncs_insert AFTER INSERT ON sync_batches BEGIN UPDATE workspace_summary_revisions SET revision=lower(hex(randomblob(16))),dirty=1 WHERE workspace_id=NEW.workspace_id AND dirty=0; END;
CREATE TRIGGER summary_revision_syncs_update AFTER UPDATE ON sync_batches BEGIN UPDATE workspace_summary_revisions SET revision=lower(hex(randomblob(16))),dirty=1 WHERE workspace_id IN (OLD.workspace_id,NEW.workspace_id) AND dirty=0; END;
CREATE TRIGGER summary_revision_syncs_delete AFTER DELETE ON sync_batches BEGIN UPDATE workspace_summary_revisions SET revision=lower(hex(randomblob(16))),dirty=1 WHERE workspace_id=OLD.workspace_id AND dirty=0; END;
CREATE TABLE ingest_deletions (
    workspace_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('metric','workout')),
    id TEXT NOT NULL CHECK (length(id)<=256 AND instr(id,char(0))=0),
    permanent INTEGER NOT NULL CHECK (permanent IN (0,1)),
    generated_at TEXT NOT NULL,
    recreate_export_id TEXT,
    PRIMARY KEY (workspace_id,device_id,kind,id),
    FOREIGN KEY (workspace_id,device_id) REFERENCES workspace_devices(workspace_id,device_id) ON DELETE CASCADE
);

-- Health rows use their batch's client timestamp; an export ID must not change that timestamp.
CREATE TRIGGER sync_batches_generation_immutable AFTER UPDATE OF generated_at ON sync_batches
WHEN OLD.generated_at<>NEW.generated_at
BEGIN
    SELECT RAISE(ABORT,'export generation is immutable');
END;

-- Read-only views with v1's exact columns and text values, decoded in SQL. The mover verifies
-- a v2 copy through them against the v1 source, independently of the Worker's encoder.
CREATE VIEW health_metrics_v1 AS SELECT w.id AS workspace_id,d.device_id AS device_id,CASE typeof(r.rid) WHEN 'text' THEN r.rid WHEN 'blob' THEN 'healthkit:'||CASE length(r.rid) WHEN 16 THEN substr(hex(r.rid),1,8)||'-'||substr(hex(r.rid),9,4)||'-'||substr(hex(r.rid),13,4)||'-'||substr(hex(r.rid),17,4)||'-'||substr(hex(r.rid),21,12) ELSE lower(substr(hex(substr(r.rid,2)),1,8)||'-'||substr(hex(substr(r.rid,2)),9,4)||'-'||substr(hex(substr(r.rid,2)),13,4)||'-'||substr(hex(substr(r.rid,2)),17,4)||'-'||substr(hex(substr(r.rid,2)),21,12)) END END AS id,t.value AS type,r.value AS value,u.value AS unit,strftime('%Y-%m-%dT%H:%M:%S',(r.start_at-((r.start_at%1000000)+1000000)%1000000)/1000000,'unixepoch')||'.'||printf('%06d',((r.start_at%1000000)+1000000)%1000000)||'Z' AS start_at,strftime('%Y-%m-%dT%H:%M:%S',(r.end_at-((r.end_at%1000000)+1000000)%1000000)/1000000,'unixepoch')||'.'||printf('%06d',((r.end_at%1000000)+1000000)%1000000)||'Z' AS end_at,o.name AS source_name,CASE WHEN o.has_bundle=1 THEN o.bundle_id END AS source_bundle_id,coalesce(r.metadata,'{}') AS metadata,s.export_id AS export_id FROM health_metrics r JOIN workspaces w ON w.wk=r.wk JOIN devices d ON d.dev=r.dev JOIN strings t ON t.sid=r.type JOIN strings u ON u.sid=r.unit JOIN sources o ON o.src=r.src JOIN sync_batches s ON s.batch=r.batch;
CREATE VIEW health_workouts_v1 AS SELECT w.id AS workspace_id,d.device_id AS device_id,CASE typeof(r.rid) WHEN 'text' THEN r.rid WHEN 'blob' THEN 'healthkit:'||CASE length(r.rid) WHEN 16 THEN substr(hex(r.rid),1,8)||'-'||substr(hex(r.rid),9,4)||'-'||substr(hex(r.rid),13,4)||'-'||substr(hex(r.rid),17,4)||'-'||substr(hex(r.rid),21,12) ELSE lower(substr(hex(substr(r.rid,2)),1,8)||'-'||substr(hex(substr(r.rid,2)),9,4)||'-'||substr(hex(substr(r.rid,2)),13,4)||'-'||substr(hex(substr(r.rid,2)),17,4)||'-'||substr(hex(substr(r.rid,2)),21,12)) END END AS id,t.value AS activity_type,strftime('%Y-%m-%dT%H:%M:%S',(r.start_at-((r.start_at%1000000)+1000000)%1000000)/1000000,'unixepoch')||'.'||printf('%06d',((r.start_at%1000000)+1000000)%1000000)||'Z' AS start_at,strftime('%Y-%m-%dT%H:%M:%S',(r.end_at-((r.end_at%1000000)+1000000)%1000000)/1000000,'unixepoch')||'.'||printf('%06d',((r.end_at%1000000)+1000000)%1000000)||'Z' AS end_at,r.duration_seconds AS duration_seconds,r.total_energy_kcal AS total_energy_kcal,r.active_energy_kcal AS active_energy_kcal,r.distance_meters AS distance_meters,o.name AS source_name,CASE WHEN o.has_bundle=1 THEN o.bundle_id END AS source_bundle_id,coalesce(r.metadata,'{}') AS metadata,s.export_id AS export_id FROM health_workouts r JOIN workspaces w ON w.wk=r.wk JOIN devices d ON d.dev=r.dev JOIN strings t ON t.sid=r.activity_type JOIN sources o ON o.src=r.src JOIN sync_batches s ON s.batch=r.batch;
CREATE VIEW sync_batches_v1 AS SELECT workspace_id,export_id,device_id,generated_at,received_at,schema_version,timezone,source,date_range_start,date_range_end,metrics_count,workouts_count FROM sync_batches;
