CREATE TABLE billing_workspaces (
    id TEXT PRIMARY KEY NOT NULL
);
CREATE TABLE workspace_billing (
    workspace_id TEXT PRIMARY KEY NOT NULL REFERENCES workspace_routes(workspace_id) ON DELETE CASCADE,
    billing_id TEXT NOT NULL REFERENCES billing_workspaces(id)
);
CREATE TABLE entitlements (
    original_transaction_id TEXT NOT NULL,
    workspace_id TEXT NOT NULL REFERENCES billing_workspaces(id) ON DELETE CASCADE,
    product_id TEXT NOT NULL,
    environment TEXT NOT NULL CHECK(environment IN ('Production','Sandbox')),
    expires_at TEXT,
    revoked_at TEXT,
    signed_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    PRIMARY KEY(original_transaction_id,workspace_id)
);
CREATE INDEX entitlements_workspace ON entitlements(workspace_id);
