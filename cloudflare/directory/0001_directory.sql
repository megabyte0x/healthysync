CREATE TABLE routing_state (
    id INTEGER PRIMARY KEY CHECK (id=1),
    active INTEGER NOT NULL CHECK (active IN (0,1)),
    bootstrapped INTEGER NOT NULL CHECK (bootstrapped IN (0,1) AND active<=bootstrapped)
);
INSERT INTO routing_state VALUES (1,0,0);

CREATE TABLE shards (
    binding TEXT PRIMARY KEY NOT NULL,
    provision INTEGER NOT NULL CHECK (provision IN (0,1)),
    writable INTEGER NOT NULL CHECK (writable IN (0,1) AND provision<=writable)
);
INSERT INTO shards VALUES ('DB',0,0),('SHARD_1',1,1),('SHARD_2',1,1);

CREATE TABLE workspace_routes (
    workspace_id TEXT PRIMARY KEY NOT NULL,
    binding TEXT NOT NULL REFERENCES shards(binding)
);
CREATE TABLE token_routes (
    token_hash TEXT PRIMARY KEY NOT NULL,
    workspace_id TEXT NOT NULL REFERENCES workspace_routes(workspace_id) ON DELETE CASCADE
);
CREATE INDEX token_routes_workspace ON token_routes(workspace_id);

CREATE TABLE workspace_moves (
    workspace_id TEXT PRIMARY KEY NOT NULL REFERENCES workspace_routes(workspace_id),
    source TEXT NOT NULL REFERENCES shards(binding),
    target TEXT NOT NULL REFERENCES shards(binding),
    phase TEXT NOT NULL CHECK (phase IN ('copy','cleanup'))
);
