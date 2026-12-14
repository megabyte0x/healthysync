# HealthSync upload API

The iOS app posts JSON batches to the confirmed backend. Enter a base URL (without `/api/apple-health/sync`) in the app.

```http
POST /api/apple-health/sync
Authorization: Bearer <upload-token>
Content-Type: application/json
X-Device-Id: <stable-local-device-id>
X-App-Version: <app-version>
```

See the [example request and response fields](README.md#api) for the self-hosted backend. The app sends schema version 2; the backend also accepts version 1. Use HTTPS in production.

## Retries and deletions

Each batch has an `export_id` that stays the same on retries. A workspace stores at most one batch per export ID. Raw HealthKit records use IDs of the form `healthkit:{sample_uuid}`; daily summaries use separate deterministic IDs. Record IDs are scoped to the workspace and device.

Resumed or overlapping historical imports can submit the same records under different batch export IDs. Custom receivers must deduplicate by record ID within the authenticated workspace, originating device, and record kind. Batch-level deduplication alone does not prevent duplicate records.

Incremental uploads can also include `deletions`, an array of objects with a record `id` and a `kind` of `metric` or `workout`. Apply deletions only in the authenticated workspace and for the originating device. Retrying a deletion of an already-absent record is safe.

## Workout records

Activity names use HealthKit's lowerCamelCase names, such as `elliptical`, `rowing`, and `highIntensityIntervalTraining`. An explicit Other workout is `other`; unrecognized activity types use `hk_<rawValue>`. The numeric type is retained as a string in `metadata.hk_workout_activity_type`.

These fields are sent when available from HealthKit and allowed by read access:

| Field | Meaning |
| --- | --- |
| `active_energy_kcal` | Active energy from workout statistics or the legacy workout energy value. |
| `total_energy_kcal` | Active plus basal energy. Omitted when either component is unavailable. |
| `distance_meters` | Recorded workout distance, otherwise the sum of associated distance statistics, including rowing on supported iOS versions. |
| `metadata.average_heart_rate_bpm` | Average associated heart rate. |
| `metadata.max_heart_rate_bpm` | Maximum associated heart rate. |
| `metadata.average_mets` | Average METs from workout metadata or associated physical-effort statistics, in kcal/(kg·hour). |
| `metadata.workout_effort_score` | Latest related effort rating, falling back to associated workout statistics on iOS 18+. |
| `metadata.estimated_workout_effort_score` | Latest related estimated effort rating, with the same fallback on iOS 18+. |

Metadata values are strings, including numeric summaries. Source metadata is retained. Missing values are omitted, not filled with zero. Earlier app builds could report active energy as `total_energy_kcal`; use `active_energy_kcal` for active calories. Already queued payloads keep their saved values.

- Selecting Workouts requests read access to supporting types. To request permissions again, open **Settings → Apple Health Access**. Missing optional effort access does not prevent workout export. Raw heart-rate samples remain separate from workout summaries.
- Summaries are snapshots from incremental reads, recent rereads, and backfill. Daily maintenance rereads today and the previous three local calendar days. Manually backfill the affected dates to pick up older edits.
- See Apple's [workout statistics API](https://developer.apple.com/documentation/healthkit/hkworkout/statistics(for:)) and [related effort predicate](https://developer.apple.com/documentation/healthkit/hkquery/predicateforworkouteffortsamplesrelated(workout:activity:)).

## Workout routes

Route uploads are opt-in because GPS points can reveal home and usual locations. They use a separate endpoint so existing sync payloads and older backends are unaffected.

```http
POST /api/apple-health/routes
Authorization: Bearer <upload-token>
Content-Type: application/json
```

Each request carries at most 2,000 points. Larger routes use 1-based `part` and `parts` values and reuse the same `export_id` for all parts of that route upload.

`start_at`, `end_at`, and `source_name` are optional. If either bound is omitted, the backend derives that bound from the timestamps of all points in the completed export. When provided, explicit bounds must be chronologically ordered, and all parts in an export must use matching metadata. `source_name` may be omitted.

```json
{
  "device_id": "device-id",
  "export_id": "00000000-0000-0000-0000-000000000000",
  "route_id": "healthkit:route-uuid",
  "workout_id": "healthkit:workout-uuid",
  "part": 1,
  "parts": 2,
  "points": [
    {"t": "2026-11-21T07:38:29.000Z", "lat": 0.0, "lon": 0.0, "alt": 0.0,
     "h_acc": 0.0, "v_acc": 0.0, "speed": 0.0, "course": 0.0}
  ]
}
```

Parts contain at most 2,000 points and are staged per workspace, device, route, and export. An export may contain at most 100,000 points total; larger exports are rejected with `413 Payload Too Large`. The backend exposes only the last complete route; it atomically replaces that route after every part arrives. Retrying an identical part is safe. Reusing a part number with different points or metadata returns `409 Conflict`.

Route deletions use the same endpoint and are scoped to the authenticated workspace and the request's device:

```json
{
  "device_id": "device-id",
  "export_id": "00000000-0000-0000-0000-000000000000",
  "deleted_route_ids": ["healthkit:route-uuid"]
}
```

`deleted_route_ids` may also accompany a route part. Deletion retries are recorded by workspace, device, and export ID, so replaying an acknowledged deletion cannot remove a later route with the same ID. Reusing an export ID with a different deletion list returns `409 Conflict`. The read endpoint uses the self-hosted read token and returns all complete routes for the workout, optionally filtered by device:

```http
GET /api/apple-health/workouts/{workout_id}/route?device_id=<stable-local-device-id>
Authorization: Bearer <read-token>
```

An unsupported backend can return `404`; clients should stop sending route data to that destination while continuing ordinary sync.
