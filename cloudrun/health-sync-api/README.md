# HealthSync on Tencent CloudBase

This deployment runs the upstream HealthSync API with a CloudBase PostgreSQL storage adapter in a single self-hosted workspace. This option does not modify the hosted Cloudflare service. Hosted provisioning and GPS route endpoints are unavailable. The optional remote MCP server provides read-only access through Casdoor OAuth.

1. Create a dedicated CloudBase PostgreSQL environment. Apply the SQL files in `cloudbase/migrations/` in filename order using an administrative migration connection.
2. From the repository root run `python3 scripts/prepare_cloudrun_context.py /tmp/healthsync-cloudrun`. Deploy that directory as a CloudBase Run container on port 8080 with a readiness probe at `/ready`.
3. Configure `CLOUDBASE_ENV_ID`, `CLOUDBASE_APIKEY`, `API_TOKEN` and `READ_TOKEN` as runtime secrets. The CloudBase key must have service-role access to the RPCs. Generate distinct random upload and read tokens. Give only the upload token to the iOS client.
4. For remote MCP, set `HEALTH_MCP_ENABLED=1` and `HEALTH_PUBLIC_URL` to the externally reachable HTTPS base URL. Prefer a dedicated hostname with root routing and ensure the proxy forwards OAuth discovery URLs and preserves authentication headers.
5. Create a confidential Casdoor application with authorization-code and refresh-token grants and scopes `openid profile offline_access`. Register the exact redirect URI `<HEALTH_PUBLIC_URL>/auth/callback`. Set `CASDOOR_ISSUER`, `CASDOOR_CLIENT_ID`, `CASDOOR_CLIENT_SECRET`, `CASDOOR_ALLOWED_ORG` and `CASDOOR_ALLOWED_USER`. The allowlist identifies the sole account authorized to query the workspace.
6. Set `MCP_SIGNING_KEY` to a random secret from `openssl rand -hex 32`. Generate `MCP_STORAGE_KEY` with `python -c 'from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())'`. Keep both stable across deployments. Connect the MCP client to `<HEALTH_PUBLIC_URL>/mcp`.

Check `/ready`, perform a synthetic sync and verify that the upload token cannot read samples. With MCP enabled, check that anonymous requests receive an OAuth challenge and that the allowed Casdoor account can query the synthetic samples.

Run the synthetic tests from the repository root after installing both backend and CloudRun requirements and pytest:

```sh
python -m pytest -q Tests/backend cloudrun/health-sync-api
```

## Gateway and OAuth discovery

Use a public HTTPS hostname that can forward the OAuth discovery paths to the container. For a root deployment, forward the root paths unchanged, including `/mcp`, `/auth/callback`, and `/.well-known/*`. For a prefix such as `/health`, strip that prefix before forwarding application requests. Forward the root RFC 8414 discovery path `/.well-known/oauth-authorization-server/health` unchanged if the client uses it. The MCP challenge advertises the protected-resource discovery URL under the configured public prefix. Check the advertised metadata URLs from outside the network before connecting a client. If the gateway reserves the root discovery paths, use a reverse proxy or hostname where you control these routes.

`CASDOOR_ISSUER` must be the HTTPS origin of Casdoor with no path. The backend obtains signing keys from its `/.well-known/jwks` endpoint. Keep the public URL and callback aligned, including any prefix. Store all secrets in the container's runtime environment and retain the signing and encryption keys across upgrades to preserve OAuth sessions.

## Client and deployment checks

In HealthSync, select **My own backend**, enter the public service base URL, and use the upload token. Run a sync, then use the read token on an agent endpoint or sign in through MCP with the allowed Casdoor account. Confirm that the sample timestamps and counts match the synthetic upload. For an MCP request without credentials, check for HTTP 401 and a `WWW-Authenticate` challenge.

Keep database migrations scoped to the CloudBase SQL files listed above. Use a previous container revision to roll back the application and retain the existing database and OAuth state.

## Storage behavior and integration tests

For an installation of the original PR, apply only the two December migrations in filename order before updating the container. The upsert replaces the ingest RPC without clearing batches, tombstones or OAuth state. Previously discarded corrections need a fresh export ID.

A new batch updates existing records for the same device, kind and ID. As in the upstream API, received counts submitted metrics and workouts, including duplicates. Replaying an identical batch never reapplies stale data. Reusing its export ID with a different payload returns a conflict.

The agent digest uses one PostgreSQL statement for all three detail pages, the catalog and the complete daily summaries. The statement snapshot excludes later commits. Each subsequent HTTP request gets a new snapshot. Limit and offset affect only details. The database still processes all matching samples, so date filters reduce work for long histories.

For integration tests install the backend requirements and put PostgreSQL's initdb and pg_ctl on PATH. Run as a non-root user on Unix. Tests create temporary socket-only clusters, apply all migrations, exercise the service role and stop the clusters on teardown.

```sh
TEST_CLOUDBASE_POSTGRES=1 python -m pytest -q cloudrun/health-sync-api/test_postgres.py
```
