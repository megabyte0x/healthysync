# Self-hosted HealthSync API

This FastAPI service stores uploads in Postgres and exposes read APIs for metrics, workouts, and sync batches. It is separate from the [official hosted API](../cloudflare/README.md).

For the public walkthroughs, see [server setup](https://healthysync.app/docs/self-hosting), [operations](https://healthysync.app/docs/operations), and [agent access](https://healthysync.app/docs/agent-access).

To implement your own receiver, see the [upload contract](UPLOAD_API.md).

## Local Docker Compose setup

Run from the repository root. You need Docker with Compose and Python 3.11+ for the token helper.

1. Copy the environment template:

```bash
cp .env.example .env
```

2. Generate two tokens:

```bash
python3 -m backend.scripts.generate_token
python3 -m backend.scripts.generate_token
```

3. In `.env`, set a URL-safe `POSTGRES_PASSWORD` and use the two generated values for `API_TOKEN` and `TOKEN_HASH_SECRET`, respectively. Keep `.env` out of version control.

4. Start Postgres and the API. The API applies the database migrations on startup:

```bash
docker compose up --build --wait --wait-timeout 120
curl --fail --max-time 5 http://127.0.0.1:8080/ready
```

The readiness check returns `{"ok":true}` when the API can query the workspace table in Postgres, or HTTP 503 when the check fails. `/health` only checks that the API process responds. If startup or readiness fails, check `docker compose ps` and `docker compose logs api db`.

For a disposable installation, [post and read a synthetic sync](#synthetic-first-sync) before using real Apple Health data.

Enter `http://127.0.0.1:8080` and `API_TOKEN` in HealthSync settings on the iOS simulator. For a real iPhone, use an HTTPS URL reachable from the phone, or use your Mac's LAN address for same-Wi-Fi testing.

## Managed Postgres setup

Use PostgreSQL 15 or later and a role that can create and migrate objects in the `public` schema. On Supabase, use the `postgres` role for migrations so the schema hardening can apply its grants and row-level security rules. Standard PostgreSQL does not need Supabase roles.

1. Create a Postgres database with your provider.
2. Copy the provider's Postgres connection string.
3. Set environment variables where the API will run:

```bash
export DATABASE_URL='postgresql+psycopg://USER:PASSWORD@HOST:PORT/DATABASE'
export API_TOKEN="$(python3 -m backend.scripts.generate_token)"
export TOKEN_HASH_SECRET="$(python3 -m backend.scripts.generate_token)"
```

4. Install dependencies:

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r backend/requirements.txt
```

5. Run migrations:

```bash
alembic upgrade head
```

6. Start the API:

```bash
uvicorn backend.main:app --host 0.0.0.0 --port 8080
```

For production iPhone sync, deploy this API behind HTTPS and enter the deployed base URL plus `API_TOKEN` in HealthSync settings.

## Optional workspace provisioning

Enable this mode if your FastAPI deployment should issue workspace-scoped ingest tokens and read-only agent tokens. Apps and agents never receive database credentials.

Set the hosted environment:

```bash
export DATABASE_URL='postgresql+psycopg://USER:PASSWORD@HOST:PORT/DATABASE'
export API_TOKEN="$(python3 -m backend.scripts.generate_token)"
export TOKEN_HASH_SECRET="$(python3 -m backend.scripts.generate_token)"
export HOSTED_PUBLIC_BASE_URL='https://api.example.com'
export HOSTED_PROVISIONING_ENABLED=true
```

Run migrations and start the API:

```bash
alembic upgrade head
uvicorn backend.main:app --host 0.0.0.0 --port 8080
```

When upgrading an existing optional workspace deployment to `20261118_0006`, stop old API instances before running the migration, then start the new code. The migration keeps only the newest active agent token per workspace if older rotations left duplicates. The new unique index is incompatible with the old insert-before-revoke rotation code.

Before upgrading an existing backend to revision `20261124_0007`, run `alembic upgrade head` before starting the new API code. This migration is required even when route sync is never enabled: workspace reset/deletion handlers reference the new route tables and will fail if those tables are absent.

Provision a workspace:

```bash
curl -X POST "$HOSTED_PUBLIC_BASE_URL/api/hosted/workspaces" \
  -H "Content-Type: application/json" \
  -d '{"label":"Personal Health"}'
```

The response includes `workspace_id`, `backend_url`, `ingest_token`, `agent_endpoint`, and `agent_token`. Configure the iOS app with `backend_url` and `ingest_token`. Save both tokens securely, and give AI agents only `agent_endpoint` and `agent_token`.

Read aggregated health data from the private agent endpoint:

```bash
curl -H "Authorization: Bearer $AGENT_TOKEN" \
  "$HOSTED_PUBLIC_BASE_URL/api/agent/health-data"
```

## Tables

The migration creates:

- `workspaces`
- `workspace_devices`
- `access_tokens`
- `devices`
- `sync_batches`
- `health_metrics`
- `health_workouts`
- `health_workout_routes`
- `health_workout_route_parts`
- `health_workout_route_exports`

Metric and workout rows are unique by `workspace_id`, `device_id`, and HealthKit record `id`, so app retries are safe without mixing hosted workspaces. Incremental deletion requests use the same workspace/device scope and are idempotent.

## API

API liveness and database readiness:

```bash
curl http://127.0.0.1:8080/health
curl --fail --max-time 5 http://127.0.0.1:8080/ready
```

List sync batches:

```bash
curl -H "Authorization: Bearer $API_TOKEN" \
  "http://127.0.0.1:8080/api/apple-health/syncs?device_id=device-1"
```

List metrics:

```bash
curl -H "Authorization: Bearer $API_TOKEN" \
  "http://127.0.0.1:8080/api/apple-health/metrics?device_id=device-1&type=stepCount"
```

List workouts:

```bash
curl -H "Authorization: Bearer $API_TOKEN" \
  "http://127.0.0.1:8080/api/apple-health/workouts?device_id=device-1"
```

Agent read endpoint:

```bash
curl -H "Authorization: Bearer $AGENT_TOKEN" \
  "https://api.example.com/api/agent/health-data"
```

The agent response includes raw records plus digest fields designed for AI tools:

- `agent_schema_version`
- `workspace_id`, derived from the agent token
- `page.limit`, `page.offset`, and `page.has_more`
- `catalog.metric_types`, `catalog.activity_types`, `catalog.timezones`, and `catalog.devices`
- `metrics[].timezone` and `metrics[].local_date`
- `workouts[].timezone` and `workouts[].local_date`
- `metric_daily_summaries`
- `workout_daily_summaries`

`/api/agent/metrics`, `/workouts`, and `/syncs` return `workspace_id`, `items`, and `page`. Results are sorted newest first in a stable order. To fetch only some metric types, call `/api/agent/metrics?type=...` once per type.

The database also exposes read-only SQL views for internal agent/reporting queries:

- `agent_metric_daily_summaries`
- `agent_workout_daily_summaries`

### Synthetic first sync

On a disposable local instance, set `API_TOKEN` in your shell to the value in `.env` (do not share or commit it). This writes one synthetic step sample and reads it back:

```bash
curl --fail -X POST "http://127.0.0.1:8080/api/apple-health/sync" \
  -H "Authorization: Bearer $API_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "device_id": "synthetic-smoke-test",
    "export_id": "11111111-1111-4111-8111-111111111111",
    "generated_at": "2026-05-31T10:00:00.000Z",
    "timezone": "Asia/Kolkata",
    "source": "ios-healthkit",
    "schema_version": 2,
    "date_range": {
      "start": "2026-05-30T10:00:00.000Z",
      "end": "2026-05-31T10:00:00.000Z"
    },
    "metrics": [{
      "id": "healthkit:synthetic-step",
      "type": "stepCount",
      "value": 42,
      "unit": "count",
      "start_at": "2026-05-31T09:00:00.000Z",
      "end_at": "2026-05-31T09:01:00.000Z",
      "source_name": "Synthetic example"
    }],
    "workouts": []
  }'

curl --fail -H "Authorization: Bearer $API_TOKEN" \
  "http://127.0.0.1:8080/api/apple-health/metrics?device_id=synthetic-smoke-test&type=stepCount"
```

The first upload returns `{"ok":true,"received":1,"duplicates":0,"deleted":0}`; the read returns the sample with value 42. Running the upload again reports one duplicate and keeps one sample. For deletion payloads, see the [upload contract](UPLOAD_API.md); retrying a deletion returns `deleted: 0` once the row is already absent.

## Development Tests

Backend tests use SQLite for fast local verification:

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r backend/requirements.txt
python3 -m pytest Tests/backend/test_backend_api.py -q
```
