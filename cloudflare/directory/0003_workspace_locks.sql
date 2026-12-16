ALTER TABLE workspace_routes ADD COLUMN state TEXT NOT NULL DEFAULT 'active'
    CHECK (state IN ('active','moving'));

CREATE TABLE workspace_requests (
    workspace_id TEXT NOT NULL REFERENCES workspace_routes(workspace_id) ON DELETE CASCADE,
    request_id TEXT NOT NULL,
    PRIMARY KEY (workspace_id,request_id)
);
