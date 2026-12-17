CREATE TABLE dodo_license_claims (
    key_hash TEXT PRIMARY KEY NOT NULL,
    instance_id TEXT NOT NULL UNIQUE,
    subscription_id TEXT NOT NULL UNIQUE,
    billing_id TEXT NOT NULL REFERENCES billing_workspaces(id)
);

CREATE TABLE dodo_refunded_subscriptions (
    subscription_id TEXT PRIMARY KEY NOT NULL
);
