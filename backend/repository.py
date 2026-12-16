"""Database reads and writes for the HealthSync backend.

Every write runs in one transaction: the function commits on success and rolls back and
re-raises on any error, so a failed upload never leaves half of a batch behind. Uploads are
idempotent: a record with a known ID is updated in place and counted as a duplicate.

The models declare no `relationship()`, so SQLAlchemy does not order inserts between tables.
Writers flush a parent row before they add the rows that reference it.
"""

from __future__ import annotations

from collections import defaultdict
from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
import json
import re
from typing import Any
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from sqlalchemy import Select, Table, delete, desc, func, literal, select, text, tuple_, update
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.orm import Session
from sqlalchemy.sql.elements import ColumnElement

from .config import Settings
from .models import (
    AccessTokenRecord,
    DeviceRecord,
    HealthMetricRecord,
    HealthWorkoutRecord,
    HealthWorkoutRouteDeletionExportRecord,
    HealthWorkoutRouteExportRecord,
    HealthWorkoutRoutePartRecord,
    HealthWorkoutRouteRecord,
    SyncBatchRecord,
    WorkspaceDeviceRecord,
    WorkspaceRecord,
)
from .schemas import (
    AgentCatalog,
    AgentDevice,
    HealthMetricIn,
    HealthMetricOut,
    HealthWorkoutIn,
    HealthWorkoutOut,
    HealthWorkoutRouteIn,
    HealthWorkoutRouteOut,
    HostedAgentTokenResponse,
    HostedWorkspaceResponse,
    MetricDailySummary,
    MetricListResponse,
    PageInfo,
    SyncBatchListResponse,
    SyncBatchOut,
    SyncPayloadIn,
    UploadResult,
    WORKOUT_ROUTE_DELETED_IDS_MAX,
    WORKOUT_ROUTE_PART_POINTS_MAX,
    WORKOUT_ROUTE_POINTS_PER_EXPORT_MAX,
    WorkoutDailySummary,
    WorkoutListResponse,
    WorkoutRouteListResponse,
    WorkoutRouteUploadResult,
)
from .tokens import generate_token, token_hash

SELF_HOSTED_WORKSPACE_ID = "self_hosted"

# A UUID in its canonical text form, which is how export IDs are stored.
EXPORT_ID_LENGTH = 36
# A hex SHA-256 digest, which is how content hashes are stored.
CONTENT_HASH_LENGTH = 64
# An ISO calendar date such as 2026-05-31.
LOCAL_DATE_LENGTH = 10
# The timezone used when a record's sync batch is missing or names an unknown zone.
FALLBACK_TIMEZONE_NAME = "UTC"
# Daily aggregate metric IDs end with their calendar day: healthkit:aggregate:<type>:<date>.
DAILY_AGGREGATE_ID_PREFIX = "healthkit:aggregate:"
DAILY_AGGREGATE_KINDS = ("daily_sum", "daily_average")
DAILY_AGGREGATE_DATE_PATTERN = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")
SECONDS_PER_MINUTE = 60
METERS_PER_KILOMETER = 1000
# The default page size of the list functions matches the API's default page size.
PAGE_LIMIT_DEFAULT = 100
POSTGRES_INGEST_CHUNK_SIZE = 500

assert LOCAL_DATE_LENGTH == len("2026-05-31")
assert WORKOUT_ROUTE_POINTS_PER_EXPORT_MAX > 0


class WorkoutRouteConflictError(ValueError):
    pass


class WorkoutRoutePayloadTooLargeError(ValueError):
    pass


def readiness_check(db: Session) -> bool:
    try:
        if db.get_bind().dialect.name == "postgresql":
            db.execute(text("SET LOCAL statement_timeout = '2s'"))
        db.execute(select(literal(1)).select_from(WorkspaceRecord).limit(1)).close()
    except SQLAlchemyError:
        return False
    return True


# Hosted workspaces.


def provision_hosted_workspace(
    db: Session,
    settings: Settings,
    label: str | None,
) -> HostedWorkspaceResponse:
    try:
        response = add_hosted_workspace(db, settings, label)
        db.commit()
    except Exception:
        db.rollback()
        raise

    return response


def reset_hosted_workspace(
    db: Session,
    settings: Settings,
    workspace_id: str,
    label: str | None,
) -> HostedWorkspaceResponse:
    try:
        delete_hosted_workspace_rows(db, workspace_id)
        response = add_hosted_workspace(db, settings, label)
        db.commit()
    except Exception:
        db.rollback()
        raise

    # A reset replaces the workspace, so the caller receives a new ID and new tokens.
    assert response.workspace_id.startswith("wk_")
    return response


def rotate_hosted_agent_token(
    db: Session,
    settings: Settings,
    workspace_id: str,
) -> HostedAgentTokenResponse:
    created_at = datetime.now(timezone.utc)
    agent_token = generate_token("hs_agent")

    try:
        (
            db.query(AccessTokenRecord)
            .filter(
                AccessTokenRecord.workspace_id == workspace_id,
                AccessTokenRecord.kind == "agent_read",
                AccessTokenRecord.revoked_at.is_(None),
            )
            .update({AccessTokenRecord.revoked_at: created_at}, synchronize_session=False)
        )
        db.add(
            AccessTokenRecord(
                id=generate_token("tok"),
                workspace_id=workspace_id,
                kind="agent_read",
                token_hash=token_hash(agent_token, settings.token_hash_secret),
                created_at=created_at,
            )
        )
        db.commit()
    except Exception:
        db.rollback()
        raise

    assert agent_token.startswith("hs_agent_")
    return HostedAgentTokenResponse(
        workspace_id=workspace_id,
        agent_endpoint=f"{settings.hosted_public_base_url}/api/agent/health-data",
        agent_token=agent_token,
    )


def add_hosted_workspace(
    db: Session,
    settings: Settings,
    label: str | None,
) -> HostedWorkspaceResponse:
    created_at = datetime.now(timezone.utc)
    workspace_id = generate_token("wk")
    ingest_token = generate_token("hs_ingest")
    agent_token = generate_token("hs_agent")
    assert workspace_id.startswith("wk_")
    assert ingest_token.startswith("hs_ingest_")

    db.add(WorkspaceRecord(id=workspace_id, created_at=created_at, label=label))
    # Models have no relationship(), so a single flush may insert children first.
    db.flush()
    db.add_all(
        [
            AccessTokenRecord(
                id=generate_token("tok"),
                workspace_id=workspace_id,
                kind="ingest",
                token_hash=token_hash(ingest_token, settings.token_hash_secret),
                created_at=created_at,
            ),
            AccessTokenRecord(
                id=generate_token("tok"),
                workspace_id=workspace_id,
                kind="agent_read",
                token_hash=token_hash(agent_token, settings.token_hash_secret),
                created_at=created_at,
            ),
        ]
    )

    return HostedWorkspaceResponse(
        workspace_id=workspace_id,
        backend_url=settings.hosted_public_base_url,
        ingest_token=ingest_token,
        agent_endpoint=f"{settings.hosted_public_base_url}/api/agent/health-data",
        agent_token=agent_token,
    )


def delete_hosted_workspace_rows(db: Session, workspace_id: str) -> None:
    assert workspace_id, "A workspace ID is required to delete its rows."
    # Children go first, then the workspace itself. Route deletion receipts are removed by the
    # workspace foreign key's ON DELETE CASCADE.
    for model in (
        HealthMetricRecord,
        HealthWorkoutRecord,
        HealthWorkoutRouteExportRecord,
        HealthWorkoutRoutePartRecord,
        HealthWorkoutRouteRecord,
        SyncBatchRecord,
        WorkspaceDeviceRecord,
        AccessTokenRecord,
    ):
        db.query(model).filter(model.workspace_id == workspace_id).delete(
            synchronize_session=False
        )
    db.query(WorkspaceRecord).filter(WorkspaceRecord.id == workspace_id).delete(
        synchronize_session=False
    )


# Shared upload steps.


def ensure_self_hosted_workspace(
    db: Session,
    workspace_id: str,
    received_at: datetime,
    *,
    self_hosted: bool,
) -> None:
    """Create the self-hosted workspace row on first upload; hosted workspaces already exist."""
    assert received_at.tzinfo is not None, "Timestamps written by uploads are aware."
    if self_hosted and db.get(WorkspaceRecord, workspace_id) is None:
        db.add(WorkspaceRecord(id=workspace_id, created_at=received_at, label=None))


def upsert_device(
    db: Session,
    device_id: str,
    app_version: str | None,
    received_at: datetime,
) -> None:
    assert received_at.tzinfo is not None, "Timestamps written by uploads are aware."
    device = db.get(DeviceRecord, device_id)
    if device is None:
        db.add(
            DeviceRecord(
                device_id=device_id,
                first_seen_at=received_at,
                last_seen_at=received_at,
                app_version=app_version,
            )
        )
    else:
        device.last_seen_at = received_at
        # An upload without a version header keeps the last known version.
        device.app_version = app_version or device.app_version


def upsert_postgres_device(
    db: Session, device_id: str, app_version: str | None, received_at: datetime
) -> None:
    device = pg_insert(DeviceRecord).values(
        device_id=device_id,
        first_seen_at=received_at,
        last_seen_at=received_at,
        app_version=app_version,
    )
    updates = {"last_seen_at": received_at}
    if app_version:
        updates["app_version"] = app_version
    # The upsert locks this device until commit, including when two first uploads race.
    db.execute(device.on_conflict_do_update(index_elements=[DeviceRecord.device_id], set_=updates))


def upsert_workspace_device(
    db: Session,
    workspace_id: str,
    device_id: str,
    received_at: datetime,
) -> None:
    assert received_at.tzinfo is not None, "Timestamps written by uploads are aware."
    workspace_device = db.get(WorkspaceDeviceRecord, (workspace_id, device_id))
    if workspace_device is None:
        db.add(
            WorkspaceDeviceRecord(
                workspace_id=workspace_id,
                device_id=device_id,
                created_at=received_at,
                last_seen_at=received_at,
            )
        )
    else:
        workspace_device.last_seen_at = received_at


# Metric and workout uploads.


def persist_sync_payload(
    db: Session,
    payload: SyncPayloadIn,
    app_version: str | None,
    workspace_id: str,
    *,
    self_hosted: bool,
) -> UploadResult:
    received_at = datetime.now(timezone.utc)
    export_id = str(payload.export_id)
    assert len(export_id) == EXPORT_ID_LENGTH
    duplicates = 0
    deleted = 0
    is_postgres = db.get_bind().dialect.name == "postgresql"

    try:
        if is_postgres:
            if self_hosted:
                workspace = pg_insert(WorkspaceRecord).values(
                    id=workspace_id, created_at=received_at
                )
                db.execute(workspace.on_conflict_do_nothing(index_elements=[WorkspaceRecord.id]))
            upsert_postgres_device(db, payload.device_id, app_version, received_at)
        else:
            ensure_self_hosted_workspace(db, workspace_id, received_at, self_hosted=self_hosted)
            upsert_device(db, payload.device_id, app_version, received_at)
        # Insert parents before the rows that reference them; the models have no
        # relationship(), so one flush would not order the inserts.
        db.flush()
        upsert_workspace_device(db, workspace_id, payload.device_id, received_at)

        if persist_sync_payload_is_empty(payload):
            # An empty upload only records that the device checked in; it creates no batch.
            db.commit()
            return UploadResult(ok=True, received=0, duplicates=0, deleted=0)

        persist_sync_payload_batch(db, payload, workspace_id, export_id, received_at)
        db.flush()

        if is_postgres:
            deleted, duplicates = persist_postgres_sync_records(db, payload, workspace_id)
        else:
            deleted = persist_sync_payload_deletions(db, payload, workspace_id)
            duplicates = persist_sync_payload_metrics(db, payload, workspace_id, export_id)
            duplicates += persist_sync_payload_workouts(db, payload, workspace_id, export_id)

        db.commit()
    except Exception:
        db.rollback()
        raise

    received = len(payload.metrics) + len(payload.workouts)
    assert duplicates <= received, "Each received record is a duplicate at most once."
    return UploadResult(
        ok=True,
        received=received,
        duplicates=duplicates,
        deleted=deleted,
    )


def persist_sync_payload_is_empty(payload: SyncPayloadIn) -> bool:
    if payload.metrics:
        return False
    if payload.workouts:
        return False
    if payload.deletions:
        return False
    return True


def persist_sync_payload_batch(
    db: Session,
    payload: SyncPayloadIn,
    workspace_id: str,
    export_id: str,
    received_at: datetime,
) -> None:
    """Record the batch, or refresh it when the device retries the same export."""
    assert len(export_id) == EXPORT_ID_LENGTH
    assert received_at.tzinfo is not None
    batch = db.get(SyncBatchRecord, (workspace_id, export_id))
    if batch is None:
        db.add(
            SyncBatchRecord(
                export_id=export_id,
                workspace_id=workspace_id,
                device_id=payload.device_id,
                generated_at=payload.generated_at,
                received_at=received_at,
                schema_version=payload.schema_version,
                timezone=payload.timezone,
                source=payload.source,
                date_range_start=payload.date_range.start,
                date_range_end=payload.date_range.end,
                metrics_count=len(payload.metrics),
                workouts_count=len(payload.workouts),
            )
        )
    else:
        batch.received_at = received_at
        batch.metrics_count = len(payload.metrics)
        batch.workouts_count = len(payload.workouts)


def persist_postgres_sync_records(
    db: Session, payload: SyncPayloadIn, workspace_id: str
) -> tuple[int, int]:
    metric_table = HealthMetricRecord.__table__
    workout_table = HealthWorkoutRecord.__table__
    metric_ids = sorted({item.id for item in payload.deletions if item.kind == "metric"})
    workout_ids = sorted({item.id for item in payload.deletions if item.kind == "workout"})
    deleted = delete_postgres_sync_records(db, metric_table, workspace_id, payload, metric_ids)
    deleted += delete_postgres_sync_records(db, workout_table, workspace_id, payload, workout_ids)
    duplicates = upsert_postgres_sync_records(
        db, metric_table, workspace_id, payload, payload.metrics
    )
    duplicates += upsert_postgres_sync_records(
        db, workout_table, workspace_id, payload, payload.workouts
    )
    return deleted, duplicates


def sync_record_scope(
    table: Table, workspace_id: str, device_id: str
) -> tuple[ColumnElement[bool], ColumnElement[bool]]:
    return table.c.workspace_id == workspace_id, table.c.device_id == device_id


def delete_postgres_sync_records(
    db: Session, table: Table, workspace_id: str, payload: SyncPayloadIn, ids: list[str]
) -> int:
    deleted = 0
    scope = sync_record_scope(table, workspace_id, payload.device_id)
    for start in range(0, len(ids), POSTGRES_INGEST_CHUNK_SIZE):
        chunk = ids[start : start + POSTGRES_INGEST_CHUNK_SIZE]
        result = db.execute(delete(table).where(*scope, table.c.id.in_(chunk)))
        assert result.rowcount >= 0, "Postgres reports the number of rows removed."
        deleted += result.rowcount
    return deleted


def upsert_postgres_sync_records(
    db: Session,
    table: Table,
    workspace_id: str,
    payload: SyncPayloadIn,
    records: list[HealthMetricIn] | list[HealthWorkoutIn],
) -> int:
    by_id = {record.id: record for record in records}
    export_id = str(payload.export_id)
    if len(by_id) < len(records):
        # Preserve legacy flush order and duplicate counts for repeated IDs in one upload.
        legacy = (
            persist_sync_payload_metrics if table is HealthMetricRecord.__table__
            else persist_sync_payload_workouts
        )
        return legacy(db, payload, workspace_id, export_id)

    ids = sorted(by_id)
    scope = sync_record_scope(table, workspace_id, payload.device_id)
    duplicates = 0
    for start in range(0, len(ids), POSTGRES_INGEST_CHUNK_SIZE):
        chunk = ids[start : start + POSTGRES_INGEST_CHUNK_SIZE]
        query = select(func.count()).select_from(table).where(*scope, table.c.id.in_(chunk))
        duplicates += db.execute(query).scalar_one()
        rows = [
            dict(
                by_id[key].model_dump(),
                workspace_id=workspace_id,
                device_id=payload.device_id,
                export_id=export_id,
            )
            for key in chunk
        ]
        execute_postgres_sync_upsert(db, table, rows)
    return duplicates


def execute_postgres_sync_upsert(db: Session, table: Table, rows: list[dict[str, Any]]) -> None:
    insert = pg_insert(table).values(rows)
    columns = [column for column in table.columns if not column.primary_key]
    excluded = [insert.excluded[column.key] for column in columns]
    db.execute(
        insert.on_conflict_do_update(
            index_elements=list(table.primary_key.columns),
            set_=dict(zip(columns, excluded, strict=True)),
            where=tuple_(*columns).is_distinct_from(tuple_(*excluded)),
        )
    )


def persist_sync_payload_deletions(
    db: Session,
    payload: SyncPayloadIn,
    workspace_id: str,
) -> int:
    """Delete the records that the device reports as deleted and return how many existed."""
    deleted = 0
    for deletion in payload.deletions:
        if deletion.kind == "workout":
            model = HealthWorkoutRecord
        else:
            assert deletion.kind == "metric", "The schema only allows metric or workout."
            model = HealthMetricRecord
        deleted += (
            db.query(model)
            .filter(
                model.workspace_id == workspace_id,
                model.device_id == payload.device_id,
                model.id == deletion.id,
            )
            .delete(synchronize_session=False)
        )
    return deleted


def persist_sync_payload_metrics(
    db: Session,
    payload: SyncPayloadIn,
    workspace_id: str,
    export_id: str,
) -> int:
    """Insert or update every metric and return how many already existed."""
    assert len(export_id) == EXPORT_ID_LENGTH
    duplicates = 0
    for metric in payload.metrics:
        record = db.get(HealthMetricRecord, (workspace_id, payload.device_id, metric.id))
        if record is None:
            db.add(
                HealthMetricRecord(
                    workspace_id=workspace_id,
                    device_id=payload.device_id,
                    id=metric.id,
                    type=metric.type,
                    value=metric.value,
                    unit=metric.unit,
                    start_at=metric.start_at,
                    end_at=metric.end_at,
                    source_name=metric.source_name,
                    source_bundle_id=metric.source_bundle_id,
                    metadata_json=dict(metric.metadata),
                    export_id=export_id,
                )
            )
        else:
            duplicates += 1
            record.type = metric.type
            record.value = metric.value
            record.unit = metric.unit
            record.start_at = metric.start_at
            record.end_at = metric.end_at
            record.source_name = metric.source_name
            record.source_bundle_id = metric.source_bundle_id
            record.metadata_json = dict(metric.metadata)
            record.export_id = export_id
    assert duplicates <= len(payload.metrics)
    return duplicates


def persist_sync_payload_workouts(
    db: Session,
    payload: SyncPayloadIn,
    workspace_id: str,
    export_id: str,
) -> int:
    """Insert or update every workout and return how many already existed."""
    assert len(export_id) == EXPORT_ID_LENGTH
    duplicates = 0
    for workout in payload.workouts:
        record = db.get(HealthWorkoutRecord, (workspace_id, payload.device_id, workout.id))
        if record is None:
            db.add(
                HealthWorkoutRecord(
                    workspace_id=workspace_id,
                    device_id=payload.device_id,
                    id=workout.id,
                    activity_type=workout.activity_type,
                    start_at=workout.start_at,
                    end_at=workout.end_at,
                    duration_seconds=workout.duration_seconds,
                    total_energy_kcal=workout.total_energy_kcal,
                    active_energy_kcal=workout.active_energy_kcal,
                    distance_meters=workout.distance_meters,
                    source_name=workout.source_name,
                    source_bundle_id=workout.source_bundle_id,
                    metadata_json=dict(workout.metadata),
                    export_id=export_id,
                )
            )
        else:
            duplicates += 1
            record.activity_type = workout.activity_type
            record.start_at = workout.start_at
            record.end_at = workout.end_at
            record.duration_seconds = workout.duration_seconds
            record.total_energy_kcal = workout.total_energy_kcal
            record.active_energy_kcal = workout.active_energy_kcal
            record.distance_meters = workout.distance_meters
            record.source_name = workout.source_name
            record.source_bundle_id = workout.source_bundle_id
            record.metadata_json = dict(workout.metadata)
            record.export_id = export_id
    assert duplicates <= len(payload.workouts)
    return duplicates


# Workout route uploads.
#
# A route arrives in numbered parts that share one export ID. Parts are staged until every part
# from 1 to `parts` has arrived; then the route is published, a receipt is kept per part so that
# retries are recognised as duplicates, and the staged parts are deleted. The number of staged
# parts per export is bounded by the schema's part limit, because the part number is part of the
# primary key and every staged part must agree on `parts`.


@dataclass(frozen=True)
class WorkoutRouteExportKey:
    """Names the parts of one route within one export."""

    workspace_id: str
    device_id: str
    route_id: str
    export_id: str

    def route_key(self) -> tuple[str, str, str]:
        return (self.workspace_id, self.device_id, self.route_id)

    def part_key(self, part: int) -> tuple[str, str, str, str, int]:
        assert part >= 1, "Route part numbers start at one."
        return (self.workspace_id, self.device_id, self.route_id, self.export_id, part)


def persist_workout_route_part(
    db: Session,
    payload: HealthWorkoutRouteIn,
    workspace_id: str,
    app_version: str | None,
    *,
    self_hosted: bool,
) -> WorkoutRouteUploadResult:
    received_at = datetime.now(timezone.utc)
    export_id = str(payload.export_id)
    assert len(export_id) == EXPORT_ID_LENGTH
    completed = 0
    duplicates = 0
    deleted = 0

    try:
        persist_workout_route_part_prepare(
            db,
            payload,
            workspace_id,
            app_version,
            received_at,
            self_hosted=self_hosted,
        )

        if payload.route_id is not None:
            key = WorkoutRouteExportKey(
                workspace_id=workspace_id,
                device_id=payload.device_id,
                route_id=payload.route_id,
                export_id=export_id,
            )
            part_completed, part_duplicates = persist_workout_route_part_upload(
                db, payload, key, received_at
            )
            completed += part_completed
            duplicates += part_duplicates

        if payload.deleted_route_ids:
            deletion_duplicates, deleted = persist_workout_route_deletions(
                db, payload, workspace_id, export_id, received_at
            )
            duplicates += deletion_duplicates

        db.commit()
    except Exception:
        db.rollback()
        raise

    # One request carries at most one route part and one deletion list.
    assert completed <= 1
    assert duplicates <= 2
    return WorkoutRouteUploadResult(
        ok=True,
        completed=completed,
        duplicates=duplicates,
        deleted=deleted,
    )


def persist_workout_route_part_prepare(
    db: Session,
    payload: HealthWorkoutRouteIn,
    workspace_id: str,
    app_version: str | None,
    received_at: datetime,
    *,
    self_hosted: bool,
) -> None:
    ensure_self_hosted_workspace(db, workspace_id, received_at, self_hosted=self_hosted)
    db.flush()
    # A no-op write takes the workspace row's write lock, so that concurrent uploads of the same
    # export see each other's staged parts instead of racing.
    db.execute(
        update(WorkspaceRecord)
        .where(WorkspaceRecord.id == workspace_id)
        .values(label=WorkspaceRecord.label)
    )
    upsert_device(db, payload.device_id, app_version, received_at)
    db.flush()
    upsert_workspace_device(db, workspace_id, payload.device_id, received_at)
    db.flush()


def persist_workout_route_part_upload(
    db: Session,
    payload: HealthWorkoutRouteIn,
    key: WorkoutRouteExportKey,
    received_at: datetime,
) -> tuple[int, int]:
    """Stage one route part and publish the route once its export is complete.

    Returns the number of routes completed and the number of duplicate parts, each zero or one.
    """
    # The schema's validator requires these fields whenever a route ID is present.
    assert payload.workout_id is not None
    assert payload.part is not None
    assert payload.parts is not None
    assert payload.part <= payload.parts
    assert payload.points, "A route part carries at least one point."

    points = workout_route_points_json(payload)
    part_hash = _workout_route_part_hash(
        workout_id=payload.workout_id,
        start_at=payload.start_at,
        end_at=payload.end_at,
        source_name=payload.source_name,
        part=payload.part,
        parts=payload.parts,
        points=points,
    )
    completed_export = db.execute(
        select(
            func.count(HealthWorkoutRouteExportRecord.part).label("receipt_count"),
            func.max(HealthWorkoutRouteExportRecord.part).label("max_part"),
            func.max(HealthWorkoutRouteExportRecord.parts).label("parts"),
        ).where(
            HealthWorkoutRouteExportRecord.workspace_id == key.workspace_id,
            HealthWorkoutRouteExportRecord.device_id == key.device_id,
            HealthWorkoutRouteExportRecord.route_id == key.route_id,
            HealthWorkoutRouteExportRecord.export_id == key.export_id,
        )
    ).one()
    if completed_export.receipt_count:
        persist_workout_route_part_check_retry(db, payload, key, completed_export, part_hash)
        return 0, 1

    current_summary = db.execute(
        select(
            HealthWorkoutRouteRecord.export_id,
            HealthWorkoutRouteRecord.export_started_at,
        ).where(
            HealthWorkoutRouteRecord.workspace_id == key.workspace_id,
            HealthWorkoutRouteRecord.device_id == key.device_id,
            HealthWorkoutRouteRecord.route_id == key.route_id,
        )
    ).one_or_none()
    if current_summary is not None:
        if current_summary.export_id == key.export_id:
            raise WorkoutRouteConflictError(
                "A completed route export cannot accept additional parts"
            )

    duplicates = persist_workout_route_part_stage(db, payload, key, points, received_at)
    db.flush()
    completed = persist_workout_route_part_finish(db, payload, key, current_summary, received_at)
    return completed, duplicates


def persist_workout_route_part_check_retry(
    db: Session,
    payload: HealthWorkoutRouteIn,
    key: WorkoutRouteExportKey,
    completed_export: Any,
    part_hash: str,
) -> None:
    """Accept a retry of a completed export only when it repeats a received part exactly."""
    assert payload.part is not None
    assert len(part_hash) == CONTENT_HASH_LENGTH
    # Receipts written before `parts` was stored fall back to the highest part number.
    expected_parts = completed_export.parts or completed_export.max_part
    if expected_parts != payload.parts:
        raise WorkoutRouteConflictError(
            "The number of parts cannot change within a completed export"
        )
    completed_part = db.get(HealthWorkoutRouteExportRecord, key.part_key(payload.part))
    if completed_part is None:
        raise WorkoutRouteConflictError("A completed route export cannot accept additional parts")
    if completed_part.content_hash != part_hash:
        raise WorkoutRouteConflictError("A route part cannot be replaced within the same export")


def persist_workout_route_part_stage(
    db: Session,
    payload: HealthWorkoutRouteIn,
    key: WorkoutRouteExportKey,
    points: list[dict[str, object]],
    received_at: datetime,
) -> int:
    """Add the part to the staging table and return one if it was already staged unchanged."""
    assert payload.part is not None
    assert len(points) == len(payload.points)

    staged_parts = read_staged_route_parts(db, key)
    if not staged_route_parts_match(staged_parts, payload):
        raise WorkoutRouteConflictError("All route parts must have matching metadata")

    staged_part = None
    for staged in staged_parts:
        if staged.part == payload.part:
            staged_part = staged
            break

    if staged_part is None:
        staged_point_count = _staged_route_point_count(db, staged_parts, key)
        if staged_point_count + len(points) > WORKOUT_ROUTE_POINTS_PER_EXPORT_MAX:
            raise WorkoutRoutePayloadTooLargeError(
                f"A route export cannot exceed {WORKOUT_ROUTE_POINTS_PER_EXPORT_MAX} points"
            )
        db.add(
            HealthWorkoutRoutePartRecord(
                workspace_id=key.workspace_id,
                device_id=key.device_id,
                route_id=key.route_id,
                export_id=key.export_id,
                part=payload.part,
                parts=payload.parts,
                workout_id=payload.workout_id,
                start_at=_optional_utc_datetime(payload.start_at),
                end_at=_optional_utc_datetime(payload.end_at),
                source_name=payload.source_name,
                points=points,
                point_count=len(points),
                received_at=received_at,
            )
        )
        return 0

    stored_part = db.get(HealthWorkoutRoutePartRecord, key.part_key(payload.part))
    if stored_part is None:
        raise WorkoutRouteConflictError("A route part cannot be replaced within the same export")
    if stored_part.points != points:
        raise WorkoutRouteConflictError("A route part cannot be replaced within the same export")
    return 1


def persist_workout_route_part_finish(
    db: Session,
    payload: HealthWorkoutRouteIn,
    key: WorkoutRouteExportKey,
    current_summary: Any,
    received_at: datetime,
) -> int:
    """Publish the route when every part has arrived and return how many routes completed."""
    assert payload.parts is not None
    assert received_at.tzinfo is not None

    staged_parts = read_staged_route_parts(db, key)
    staged_point_count = _staged_route_point_count(db, staged_parts, key)
    if staged_point_count > WORKOUT_ROUTE_POINTS_PER_EXPORT_MAX:
        raise WorkoutRoutePayloadTooLargeError(
            f"A route export cannot exceed {WORKOUT_ROUTE_POINTS_PER_EXPORT_MAX} points"
        )
    if not route_parts_are_complete(staged_parts, payload.parts):
        return 0

    export_started_at = min(_utc_datetime(part.received_at) for part in staged_parts)
    completed_parts = db.scalars(
        select(HealthWorkoutRoutePartRecord)
        .where(
            HealthWorkoutRoutePartRecord.workspace_id == key.workspace_id,
            HealthWorkoutRoutePartRecord.device_id == key.device_id,
            HealthWorkoutRoutePartRecord.route_id == key.route_id,
            HealthWorkoutRoutePartRecord.export_id == key.export_id,
        )
        .order_by(HealthWorkoutRoutePartRecord.part)
    ).all()

    completed = 0
    # An export that started before the published one is stale: keep its receipts, not its route.
    if route_export_is_newer(export_started_at, current_summary):
        publish_workout_route(db, payload, key, completed_parts, export_started_at, received_at)
        completed = 1
    record_workout_route_export_receipts(db, key, completed_parts)
    db.flush()
    db.query(HealthWorkoutRoutePartRecord).filter(
        HealthWorkoutRoutePartRecord.workspace_id == key.workspace_id,
        HealthWorkoutRoutePartRecord.device_id == key.device_id,
        HealthWorkoutRoutePartRecord.route_id == key.route_id,
        HealthWorkoutRoutePartRecord.export_id == key.export_id,
    ).delete(synchronize_session=False)
    return completed


def publish_workout_route(
    db: Session,
    payload: HealthWorkoutRouteIn,
    key: WorkoutRouteExportKey,
    completed_parts: Any,
    export_started_at: datetime,
    received_at: datetime,
) -> None:
    """Replace the published route with the points of every completed part, in part order."""
    assert payload.workout_id is not None
    assert export_started_at.tzinfo is not None

    first_part = completed_parts[0]
    route_points = [point for part in completed_parts for point in part.points]
    point_start_at, point_end_at = _workout_route_bounds(route_points)
    route_start_at = _optional_utc_datetime(first_part.start_at) or point_start_at
    route_end_at = _optional_utc_datetime(first_part.end_at) or point_end_at
    if route_end_at < route_start_at:
        raise WorkoutRouteConflictError("Route bounds must be in chronological order")

    current = db.get(HealthWorkoutRouteRecord, key.route_key())
    if current is None:
        db.add(
            HealthWorkoutRouteRecord(
                workspace_id=key.workspace_id,
                device_id=key.device_id,
                route_id=key.route_id,
                workout_id=payload.workout_id,
                start_at=route_start_at,
                end_at=route_end_at,
                source_name=first_part.source_name,
                points=route_points,
                export_id=key.export_id,
                export_started_at=export_started_at,
                updated_at=received_at,
            )
        )
    else:
        current.workout_id = payload.workout_id
        current.start_at = route_start_at
        current.end_at = route_end_at
        current.source_name = first_part.source_name
        current.points = route_points
        current.export_id = key.export_id
        current.export_started_at = export_started_at
        current.updated_at = received_at


def record_workout_route_export_receipts(
    db: Session,
    key: WorkoutRouteExportKey,
    completed_parts: Any,
) -> None:
    """Keep one content hash per part so that a retried part is recognised as a duplicate."""
    assert len(completed_parts) >= 1
    for staged in completed_parts:
        db.add(
            HealthWorkoutRouteExportRecord(
                workspace_id=key.workspace_id,
                device_id=key.device_id,
                route_id=key.route_id,
                export_id=key.export_id,
                part=staged.part,
                parts=staged.parts,
                content_hash=_workout_route_part_hash(
                    workout_id=staged.workout_id,
                    start_at=staged.start_at,
                    end_at=staged.end_at,
                    source_name=staged.source_name,
                    part=staged.part,
                    parts=staged.parts,
                    points=staged.points,
                ),
            )
        )


def persist_workout_route_deletions(
    db: Session,
    payload: HealthWorkoutRouteIn,
    workspace_id: str,
    export_id: str,
    received_at: datetime,
) -> tuple[int, int]:
    """Delete the listed routes once per export.

    Returns the number of duplicate deletion lists, zero or one, and the number of routes deleted.
    """
    assert payload.deleted_route_ids, "Only a request with deleted route IDs deletes routes."
    assert len(payload.deleted_route_ids) <= WORKOUT_ROUTE_DELETED_IDS_MAX
    assert len(export_id) == EXPORT_ID_LENGTH

    deletion_key = (workspace_id, payload.device_id, export_id)
    deletion_hash = _workout_route_deletion_hash(payload.deleted_route_ids)
    deletion_receipt = db.get(HealthWorkoutRouteDeletionExportRecord, deletion_key)
    if deletion_receipt is not None:
        if deletion_receipt.content_hash != deletion_hash:
            raise WorkoutRouteConflictError(
                "A deletion export cannot be changed within the same export"
            )
        return 1, 0

    db.add(
        HealthWorkoutRouteDeletionExportRecord(
            workspace_id=workspace_id,
            device_id=payload.device_id,
            export_id=export_id,
            content_hash=deletion_hash,
            created_at=received_at,
        )
    )
    deleted = 0
    for route_id in payload.deleted_route_ids:
        deleted += db.query(HealthWorkoutRouteRecord).filter(
            HealthWorkoutRouteRecord.workspace_id == workspace_id,
            HealthWorkoutRouteRecord.device_id == payload.device_id,
            HealthWorkoutRouteRecord.route_id == route_id,
        ).delete(synchronize_session=False)
        db.query(HealthWorkoutRoutePartRecord).filter(
            HealthWorkoutRoutePartRecord.workspace_id == workspace_id,
            HealthWorkoutRoutePartRecord.device_id == payload.device_id,
            HealthWorkoutRoutePartRecord.route_id == route_id,
        ).delete(synchronize_session=False)
    return 0, deleted


def workout_route_points_json(payload: HealthWorkoutRouteIn) -> list[dict[str, object]]:
    """Return the points as stored and hashed: JSON values with UTC ISO timestamps."""
    assert len(payload.points) <= WORKOUT_ROUTE_PART_POINTS_MAX
    points = [
        {
            **point.model_dump(mode="json", by_alias=False, exclude_none=False),
            "t": _utc_datetime(point.t).isoformat(),
        }
        for point in payload.points
    ]
    assert len(points) == len(payload.points)
    return points


def read_staged_route_parts(db: Session, key: WorkoutRouteExportKey) -> list[Any]:
    """Read the metadata of every staged part of one export, in part order, without points."""
    query = select(
        HealthWorkoutRoutePartRecord.part,
        HealthWorkoutRoutePartRecord.parts,
        HealthWorkoutRoutePartRecord.workout_id,
        HealthWorkoutRoutePartRecord.start_at,
        HealthWorkoutRoutePartRecord.end_at,
        HealthWorkoutRoutePartRecord.source_name,
        HealthWorkoutRoutePartRecord.point_count,
        HealthWorkoutRoutePartRecord.received_at,
    ).where(
        HealthWorkoutRoutePartRecord.workspace_id == key.workspace_id,
        HealthWorkoutRoutePartRecord.device_id == key.device_id,
        HealthWorkoutRoutePartRecord.route_id == key.route_id,
        HealthWorkoutRoutePartRecord.export_id == key.export_id,
    )
    return list(db.execute(query.order_by(HealthWorkoutRoutePartRecord.part)).all())


def staged_route_parts_match(staged_parts: list[Any], payload: HealthWorkoutRouteIn) -> bool:
    """Return whether every staged part describes the same route as the uploaded part."""
    payload_start_at = _optional_utc_datetime(payload.start_at)
    payload_end_at = _optional_utc_datetime(payload.end_at)
    for staged in staged_parts:
        if staged.parts != payload.parts:
            return False
        if staged.workout_id != payload.workout_id:
            return False
        if _optional_utc_datetime(staged.start_at) != payload_start_at:
            return False
        if _optional_utc_datetime(staged.end_at) != payload_end_at:
            return False
        if staged.source_name != payload.source_name:
            return False
    return True


def route_parts_are_complete(staged_parts: list[Any], parts: int) -> bool:
    """Return whether the staged parts are exactly the parts 1 through `parts`."""
    assert parts >= 1
    if len(staged_parts) != parts:
        return False
    return [staged.part for staged in staged_parts] == list(range(1, parts + 1))


def route_export_is_newer(export_started_at: datetime, current_summary: Any) -> bool:
    """Return whether an export should replace the published route, if there is one."""
    assert export_started_at.tzinfo is not None
    if current_summary is None:
        return True
    return export_started_at > _utc_datetime(current_summary.export_started_at)


def _staged_route_point_count(
    db: Session,
    staged_parts: list[Any],
    key: WorkoutRouteExportKey,
) -> int:
    total = 0
    for staged in staged_parts:
        if staged.point_count is not None:
            total += staged.point_count
            continue
        # Parts staged before `point_count` existed are counted from their stored points.
        points = db.scalar(
            select(HealthWorkoutRoutePartRecord.points).where(
                HealthWorkoutRoutePartRecord.workspace_id == key.workspace_id,
                HealthWorkoutRoutePartRecord.device_id == key.device_id,
                HealthWorkoutRoutePartRecord.route_id == key.route_id,
                HealthWorkoutRoutePartRecord.export_id == key.export_id,
                HealthWorkoutRoutePartRecord.part == staged.part,
            )
        )
        total += len(points or [])
    return total


def _workout_route_part_hash(
    *,
    workout_id: str,
    start_at: datetime | None,
    end_at: datetime | None,
    source_name: str | None,
    part: int,
    parts: int,
    points: list[dict[str, object]],
) -> str:
    assert part >= 1
    assert part <= parts
    content = {
        "workout_id": workout_id,
        "start_at": _optional_utc_isoformat(start_at),
        "end_at": _optional_utc_isoformat(end_at),
        "source_name": source_name,
        "part": part,
        "parts": parts,
        "points": points,
    }
    digest = _canonical_json_sha256(content)
    assert len(digest) == CONTENT_HASH_LENGTH
    return digest


def _workout_route_deletion_hash(route_ids: list[str]) -> str:
    # Sorting makes the hash independent of the order in which the device listed the routes.
    content = {"deleted_route_ids": sorted(route_ids)}
    digest = _canonical_json_sha256(content)
    assert len(digest) == CONTENT_HASH_LENGTH
    return digest


def _canonical_json_sha256(content: dict[str, object]) -> str:
    """Hash JSON with every option that affects the bytes spelled out, so hashes stay stable."""
    encoded = json.dumps(
        content,
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=True,
    ).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


# Reads.


def list_workout_routes(
    db: Session,
    *,
    workspace_id: str,
    workout_id: str,
    device_id: str | None = None,
) -> WorkoutRouteListResponse:
    statement = select(HealthWorkoutRouteRecord).where(
        HealthWorkoutRouteRecord.workspace_id == workspace_id,
        HealthWorkoutRouteRecord.workout_id == workout_id,
    )
    if device_id:
        statement = statement.where(HealthWorkoutRouteRecord.device_id == device_id)
    records = db.scalars(
        statement.order_by(HealthWorkoutRouteRecord.device_id, HealthWorkoutRouteRecord.route_id)
    ).all()
    response = WorkoutRouteListResponse(
        workspace_id=workspace_id,
        workout_id=workout_id,
        items=[
            HealthWorkoutRouteOut(
                device_id=record.device_id,
                route_id=record.route_id,
                workout_id=record.workout_id,
                start_at=record.start_at,
                end_at=record.end_at,
                source_name=record.source_name,
                points=record.points,
                export_id=record.export_id,
            )
            for record in records
        ],
    )
    assert len(response.items) == len(records)
    return response


def list_metrics(
    db: Session,
    *,
    workspace_id: str,
    device_id: str | None = None,
    metric_type: str | None = None,
    start_at: datetime | None = None,
    end_at: datetime | None = None,
    limit: int = PAGE_LIMIT_DEFAULT,
    offset: int = 0,
) -> MetricListResponse:
    assert limit >= 1
    assert offset >= 0
    statement: Select[tuple[HealthMetricRecord]] = select(HealthMetricRecord).where(
        HealthMetricRecord.workspace_id == workspace_id
    )
    if device_id:
        statement = statement.where(HealthMetricRecord.device_id == device_id)
    statement = metric_filters(statement, metric_type, start_at, end_at)

    ordered = statement.order_by(
        desc(HealthMetricRecord.start_at),
        HealthMetricRecord.device_id,
        HealthMetricRecord.id,
    )
    # One extra row tells whether another page follows without a second count query.
    records = db.scalars(ordered.limit(limit + 1).offset(offset)).all()
    page_records, page = page_of(records, limit, offset)
    timezone_lookup = load_batch_timezones(db, page_records)
    return MetricListResponse(
        workspace_id=workspace_id,
        items=[metric_record_to_schema(record, timezone_lookup) for record in page_records],
        page=page,
    )


def list_metric_summary_items(
    db: Session,
    *,
    workspace_id: str,
    metric_type: str | None = None,
    start_at: datetime | None = None,
    end_at: datetime | None = None,
) -> list[HealthMetricOut]:
    statement: Select[tuple[HealthMetricRecord]] = select(HealthMetricRecord).where(
        HealthMetricRecord.workspace_id == workspace_id
    )
    statement = metric_filters(statement, metric_type, start_at, end_at)

    records = db.scalars(statement.order_by(desc(HealthMetricRecord.start_at))).all()
    timezone_lookup = load_batch_timezones(db, records)
    items = [metric_record_to_schema(record, timezone_lookup) for record in records]
    assert len(items) == len(records)
    return items


def metric_filters(
    statement: Select[tuple[HealthMetricRecord]],
    metric_type: str | None,
    start_at: datetime | None,
    end_at: datetime | None,
) -> Select[tuple[HealthMetricRecord]]:
    """Apply the optional type and time-window filters shared by metric reads."""
    if metric_type:
        statement = statement.where(HealthMetricRecord.type == metric_type)
    if start_at:
        statement = statement.where(HealthMetricRecord.start_at >= start_at)
    if end_at:
        statement = statement.where(HealthMetricRecord.end_at <= end_at)
    return statement


def list_workouts(
    db: Session,
    *,
    workspace_id: str,
    device_id: str | None = None,
    activity_type: str | None = None,
    start_at: datetime | None = None,
    end_at: datetime | None = None,
    limit: int = PAGE_LIMIT_DEFAULT,
    offset: int = 0,
) -> WorkoutListResponse:
    assert limit >= 1
    assert offset >= 0
    statement: Select[tuple[HealthWorkoutRecord]] = select(HealthWorkoutRecord).where(
        HealthWorkoutRecord.workspace_id == workspace_id
    )
    if device_id:
        statement = statement.where(HealthWorkoutRecord.device_id == device_id)
    if activity_type:
        statement = statement.where(HealthWorkoutRecord.activity_type == activity_type)
    statement = workout_time_filters(statement, start_at, end_at)

    ordered = statement.order_by(
        desc(HealthWorkoutRecord.start_at),
        HealthWorkoutRecord.device_id,
        HealthWorkoutRecord.id,
    )
    # One extra row tells whether another page follows without a second count query.
    records = db.scalars(ordered.limit(limit + 1).offset(offset)).all()
    page_records, page = page_of(records, limit, offset)
    timezone_lookup = load_batch_timezones(db, page_records)
    return WorkoutListResponse(
        workspace_id=workspace_id,
        items=[workout_record_to_schema(record, timezone_lookup) for record in page_records],
        page=page,
    )


def list_workout_summary_items(
    db: Session,
    *,
    workspace_id: str,
    start_at: datetime | None = None,
    end_at: datetime | None = None,
) -> list[HealthWorkoutOut]:
    statement: Select[tuple[HealthWorkoutRecord]] = select(HealthWorkoutRecord).where(
        HealthWorkoutRecord.workspace_id == workspace_id
    )
    statement = workout_time_filters(statement, start_at, end_at)

    records = db.scalars(statement.order_by(desc(HealthWorkoutRecord.start_at))).all()
    timezone_lookup = load_batch_timezones(db, records)
    items = [workout_record_to_schema(record, timezone_lookup) for record in records]
    assert len(items) == len(records)
    return items


def workout_time_filters(
    statement: Select[tuple[HealthWorkoutRecord]],
    start_at: datetime | None,
    end_at: datetime | None,
) -> Select[tuple[HealthWorkoutRecord]]:
    """Apply the optional time-window filters shared by workout reads."""
    if start_at:
        statement = statement.where(HealthWorkoutRecord.start_at >= start_at)
    if end_at:
        statement = statement.where(HealthWorkoutRecord.end_at <= end_at)
    return statement


def list_sync_batches(
    db: Session,
    *,
    workspace_id: str,
    device_id: str | None = None,
    start_at: datetime | None = None,
    end_at: datetime | None = None,
    limit: int = PAGE_LIMIT_DEFAULT,
    offset: int = 0,
) -> SyncBatchListResponse:
    assert limit >= 1
    assert offset >= 0
    statement: Select[tuple[SyncBatchRecord]] = select(SyncBatchRecord).where(
        SyncBatchRecord.workspace_id == workspace_id
    )
    if device_id:
        statement = statement.where(SyncBatchRecord.device_id == device_id)
    # A batch matches when its date range overlaps the requested window.
    if start_at:
        statement = statement.where(SyncBatchRecord.date_range_end >= start_at)
    if end_at:
        statement = statement.where(SyncBatchRecord.date_range_start <= end_at)

    ordered = statement.order_by(desc(SyncBatchRecord.received_at), SyncBatchRecord.export_id)
    # One extra row tells whether another page follows without a second count query.
    records = db.scalars(ordered.limit(limit + 1).offset(offset)).all()
    page_records, page = page_of(records, limit, offset)
    return SyncBatchListResponse(
        workspace_id=workspace_id,
        items=[sync_batch_record_to_schema(record) for record in page_records],
        page=page,
    )


def page_of(records: Any, limit: int, offset: int) -> tuple[Any, PageInfo]:
    """Split a `limit + 1` read into the page and whether another page follows."""
    assert limit >= 1
    assert len(records) <= limit + 1, "The read asks for at most one row past the page."
    has_more = len(records) > limit
    page_records = records[:limit]
    assert len(page_records) <= limit
    return page_records, PageInfo(limit=limit, offset=offset, has_more=has_more)


def get_agent_catalog(db: Session, workspace_id: str) -> AgentCatalog:
    metric_types = db.scalars(
        select(HealthMetricRecord.type)
        .where(HealthMetricRecord.workspace_id == workspace_id)
        .distinct()
        .order_by(HealthMetricRecord.type)
    ).all()
    activity_types = db.scalars(
        select(HealthWorkoutRecord.activity_type)
        .where(HealthWorkoutRecord.workspace_id == workspace_id)
        .distinct()
        .order_by(HealthWorkoutRecord.activity_type)
    ).all()
    timezones = db.scalars(
        select(SyncBatchRecord.timezone)
        .where(SyncBatchRecord.workspace_id == workspace_id)
        .distinct()
        .order_by(SyncBatchRecord.timezone)
    ).all()
    devices = db.scalars(
        select(WorkspaceDeviceRecord)
        .where(WorkspaceDeviceRecord.workspace_id == workspace_id)
        .order_by(WorkspaceDeviceRecord.device_id)
    ).all()
    return AgentCatalog(
        metric_types=list(metric_types),
        activity_types=list(activity_types),
        timezones=list(timezones),
        devices=[
            AgentDevice(device_id=device.device_id, label=device.label) for device in devices
        ],
    )


# Daily summaries.


def summarize_metric_items(items: list[HealthMetricOut]) -> list[MetricDailySummary]:
    grouped_by_device: dict[tuple[str, str, str, str], list[HealthMetricOut]] = defaultdict(list)
    for item in items:
        grouped_by_device[(item.local_date, item.type, item.unit, item.device_id)].append(item)

    grouped_values: dict[tuple[str, str, str], list[float]] = defaultdict(list)
    for (local_date, metric_type, unit, _), grouped_items in grouped_by_device.items():
        assert grouped_items, "A group exists only once an item was added to it."
        # The ID's device-calendar day need not match the day used for summary grouping.
        daily_aggregates = [
            item for item in grouped_items if metric_item_is_daily_aggregate(item, metric_type)
        ]
        # A device that uploaded daily aggregates is summarised from them alone, so that its
        # raw samples are not counted twice.
        summary_items = daily_aggregates or grouped_items
        grouped_values[(local_date, metric_type, unit)].extend(
            item.value for item in summary_items
        )

    summaries = []
    for (local_date, metric_type, unit), values in sorted(grouped_values.items()):
        assert values, "Every group holds at least one value."
        total = sum(values)
        summaries.append(
            MetricDailySummary(
                local_date=local_date,
                type=metric_type,
                unit=unit,
                sample_count=len(values),
                total_value=total,
                average_value=total / len(values),
                minimum_value=min(values),
                maximum_value=max(values),
            )
        )
    assert len(summaries) == len(grouped_values)
    return summaries


def metric_item_is_daily_aggregate(item: HealthMetricOut, metric_type: str) -> bool:
    """Return whether a metric is one of the app's daily aggregates for its own type."""
    if item.metadata.get("aggregation") not in DAILY_AGGREGATE_KINDS:
        return False
    if item.id[:-LOCAL_DATE_LENGTH] != f"{DAILY_AGGREGATE_ID_PREFIX}{metric_type}:":
        return False
    return DAILY_AGGREGATE_DATE_PATTERN.fullmatch(item.id[-LOCAL_DATE_LENGTH:]) is not None


def summarize_workout_items(items: list[HealthWorkoutOut]) -> list[WorkoutDailySummary]:
    grouped: dict[tuple[str, str], list[HealthWorkoutOut]] = defaultdict(list)
    for item in items:
        grouped[(item.local_date, item.activity_type)].append(item)

    summaries = []
    for (local_date, activity_type), workouts in sorted(grouped.items()):
        assert workouts, "A group exists only once a workout was added to it."
        distance_values = [
            workout.distance_meters
            for workout in workouts
            if workout.distance_meters is not None
        ]
        total_energy_values = [
            workout.total_energy_kcal
            for workout in workouts
            if workout.total_energy_kcal is not None
        ]
        active_energy_values = [
            workout.active_energy_kcal
            for workout in workouts
            if workout.active_energy_kcal is not None
        ]
        duration_seconds = sum(workout.duration_seconds for workout in workouts)
        summaries.append(
            WorkoutDailySummary(
                local_date=local_date,
                activity_type=activity_type,
                workout_count=len(workouts),
                duration_minutes=duration_seconds / SECONDS_PER_MINUTE,
                distance_km=sum_or_none(distance_values, divisor=METERS_PER_KILOMETER),
                total_energy_kcal=sum_or_none(total_energy_values, divisor=1),
                active_energy_kcal=sum_or_none(active_energy_values, divisor=1),
            )
        )
    assert len(summaries) == len(grouped)
    return summaries


def sum_or_none(values: list[float], *, divisor: int) -> float | None:
    """Return the scaled sum, or None when no workout reported the value at all."""
    assert divisor >= 1
    if not values:
        return None
    if divisor == 1:
        # Summing without dividing keeps the exact float that the API returned before.
        return sum(values)
    return sum(values) / divisor


# Record conversion.


def load_batch_timezones(
    db: Session,
    records: Any,
) -> dict[tuple[str, str], str]:
    """Map each record's (workspace, export) to the timezone its sync batch reported."""
    keys = {(record.workspace_id, record.export_id) for record in records}
    if not keys:
        return {}
    workspace_ids = {workspace_id for workspace_id, _ in keys}
    export_ids = {export_id for _, export_id in keys}
    rows = db.execute(
        select(
            SyncBatchRecord.workspace_id,
            SyncBatchRecord.export_id,
            SyncBatchRecord.timezone,
        ).where(
            SyncBatchRecord.workspace_id.in_(workspace_ids),
            SyncBatchRecord.export_id.in_(export_ids),
        )
    ).all()
    return {
        (workspace_id, export_id): batch_timezone
        for workspace_id, export_id, batch_timezone in rows
    }


def metric_record_to_schema(
    record: HealthMetricRecord,
    timezone_lookup: dict[tuple[str, str], str],
) -> HealthMetricOut:
    batch_timezone = timezone_lookup.get(
        (record.workspace_id, record.export_id), FALLBACK_TIMEZONE_NAME
    )
    return HealthMetricOut(
        id=record.id,
        device_id=record.device_id,
        type=record.type,
        value=record.value,
        unit=record.unit,
        start_at=record.start_at,
        end_at=record.end_at,
        timezone=batch_timezone,
        local_date=local_date_for(record.start_at, batch_timezone),
        source_name=record.source_name,
        source_bundle_id=record.source_bundle_id,
        metadata=record.metadata_json or {},
        export_id=record.export_id,
    )


def workout_record_to_schema(
    record: HealthWorkoutRecord,
    timezone_lookup: dict[tuple[str, str], str],
) -> HealthWorkoutOut:
    batch_timezone = timezone_lookup.get(
        (record.workspace_id, record.export_id), FALLBACK_TIMEZONE_NAME
    )
    return HealthWorkoutOut(
        id=record.id,
        device_id=record.device_id,
        activity_type=record.activity_type,
        start_at=record.start_at,
        end_at=record.end_at,
        timezone=batch_timezone,
        local_date=local_date_for(record.start_at, batch_timezone),
        duration_seconds=record.duration_seconds,
        total_energy_kcal=record.total_energy_kcal,
        active_energy_kcal=record.active_energy_kcal,
        distance_meters=record.distance_meters,
        source_name=record.source_name,
        source_bundle_id=record.source_bundle_id,
        metadata=record.metadata_json or {},
        export_id=record.export_id,
    )


def sync_batch_record_to_schema(record: SyncBatchRecord) -> SyncBatchOut:
    return SyncBatchOut(
        export_id=record.export_id,
        device_id=record.device_id,
        generated_at=record.generated_at,
        received_at=record.received_at,
        schema_version=record.schema_version,
        timezone=record.timezone,
        source=record.source,
        date_range_start=record.date_range_start,
        date_range_end=record.date_range_end,
        metrics_count=record.metrics_count,
        workouts_count=record.workouts_count,
    )


def local_date_for(timestamp: datetime, batch_timezone: str) -> str:
    """Return the calendar day of a timestamp in the zone its batch reported."""
    if timestamp.tzinfo is None:
        # SQLite returns naive datetimes; every stored timestamp is UTC.
        timestamp = timestamp.replace(tzinfo=timezone.utc)
    try:
        local_timezone = ZoneInfo(batch_timezone)
    except ZoneInfoNotFoundError:
        # The device reported a zone this server does not know; UTC is the documented fallback.
        local_timezone = timezone.utc
    local_date = timestamp.astimezone(local_timezone).date().isoformat()
    assert len(local_date) == LOCAL_DATE_LENGTH
    return local_date


# Time helpers.


def _utc_datetime(value: datetime) -> datetime:
    if value.tzinfo is None:
        # SQLite returns naive datetimes; every stored timestamp is UTC.
        return value.replace(tzinfo=timezone.utc)
    return value.astimezone(timezone.utc)


def _optional_utc_datetime(value: datetime | None) -> datetime | None:
    if value is None:
        return None
    return _utc_datetime(value)


def _optional_utc_isoformat(value: datetime | None) -> str | None:
    if value is None:
        return None
    return _utc_datetime(value).isoformat()


def _workout_route_bounds(points: list[dict[str, object]]) -> tuple[datetime, datetime]:
    timestamps = [
        _utc_datetime(datetime.fromisoformat(str(point["t"]).replace("Z", "+00:00")))
        for point in points
    ]
    start_at = min(timestamps)
    end_at = max(timestamps)
    assert start_at <= end_at
    return start_at, end_at
