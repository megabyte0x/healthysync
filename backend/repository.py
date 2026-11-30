from __future__ import annotations

from collections import defaultdict
from datetime import datetime, timezone
import hashlib
import json
import re
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from sqlalchemy import Select, desc, func, select, update
from sqlalchemy.orm import Session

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
    HealthMetricOut,
    HealthWorkoutOut,
    HealthWorkoutRouteIn,
    HealthWorkoutRouteOut,
    HostedAgentTokenResponse,
    HostedWorkspaceResponse,
    MAX_WORKOUT_ROUTE_POINTS_PER_EXPORT,
    MetricDailySummary,
    MetricListResponse,
    PageInfo,
    SyncBatchListResponse,
    SyncBatchOut,
    SyncPayloadIn,
    UploadResult,
    WorkoutDailySummary,
    WorkoutListResponse,
    WorkoutRouteListResponse,
    WorkoutRouteUploadResult,
)
from .tokens import generate_token, token_hash

SELF_HOSTED_WORKSPACE_ID = "self_hosted"


def provision_hosted_workspace(db: Session, settings: Settings, label: str | None) -> HostedWorkspaceResponse:
    try:
        response = add_hosted_workspace(db, settings, label)
        db.commit()
    except Exception:
        db.rollback()
        raise

    return response


def reset_hosted_workspace(db: Session, settings: Settings, workspace_id: str, label: str | None) -> HostedWorkspaceResponse:
    try:
        delete_hosted_workspace_rows(db, workspace_id)
        response = add_hosted_workspace(db, settings, label)
        db.commit()
    except Exception:
        db.rollback()
        raise

    return response


def rotate_hosted_agent_token(db: Session, settings: Settings, workspace_id: str) -> HostedAgentTokenResponse:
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

    return HostedAgentTokenResponse(
        workspace_id=workspace_id,
        agent_endpoint=f"{settings.hosted_public_base_url}/api/agent/health-data",
        agent_token=agent_token,
    )


def add_hosted_workspace(db: Session, settings: Settings, label: str | None) -> HostedWorkspaceResponse:
    created_at = datetime.now(timezone.utc)
    workspace_id = generate_token("wk")
    ingest_token = generate_token("hs_ingest")
    agent_token = generate_token("hs_agent")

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
        db.query(model).filter(model.workspace_id == workspace_id).delete(synchronize_session=False)
    db.query(WorkspaceRecord).filter(WorkspaceRecord.id == workspace_id).delete(synchronize_session=False)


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
    duplicates = 0
    deleted = 0

    try:
        if self_hosted and db.get(WorkspaceRecord, workspace_id) is None:
            db.add(WorkspaceRecord(id=workspace_id, created_at=received_at, label=None))

        device = db.get(DeviceRecord, payload.device_id)
        if device is None:
            db.add(
                DeviceRecord(
                    device_id=payload.device_id,
                    first_seen_at=received_at,
                    last_seen_at=received_at,
                    app_version=app_version,
                )
            )
        else:
            device.last_seen_at = received_at
            device.app_version = app_version or device.app_version
        # Insert parents before the rows that reference them; the models have no
        # relationship(), so one flush would not order the inserts.
        db.flush()

        workspace_device = db.get(WorkspaceDeviceRecord, (workspace_id, payload.device_id))
        if workspace_device is None:
            db.add(
                WorkspaceDeviceRecord(
                    workspace_id=workspace_id,
                    device_id=payload.device_id,
                    created_at=received_at,
                    last_seen_at=received_at,
                )
            )
        else:
            workspace_device.last_seen_at = received_at

        if not payload.metrics and not payload.workouts and not payload.deletions:
            db.commit()
            return UploadResult(ok=True, received=0, duplicates=0, deleted=0)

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
        db.flush()

        for deletion in payload.deletions:
            model = HealthWorkoutRecord if deletion.kind == "workout" else HealthMetricRecord
            deleted += (
                db.query(model)
                .filter(
                    model.workspace_id == workspace_id,
                    model.device_id == payload.device_id,
                    model.id == deletion.id,
                )
                .delete(synchronize_session=False)
            )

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

        db.commit()
    except Exception:
        db.rollback()
        raise

    return UploadResult(
        ok=True,
        received=len(payload.metrics) + len(payload.workouts),
        duplicates=duplicates,
        deleted=deleted,
    )


class WorkoutRouteConflictError(ValueError):
    pass


class WorkoutRoutePayloadTooLargeError(ValueError):
    pass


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
    content = {
        "workout_id": workout_id,
        "start_at": _optional_utc_datetime(start_at).isoformat() if start_at is not None else None,
        "end_at": _optional_utc_datetime(end_at).isoformat() if end_at is not None else None,
        "source_name": source_name,
        "part": part,
        "parts": parts,
        "points": points,
    }
    encoded = json.dumps(content, sort_keys=True, separators=(",", ":")).encode()
    return hashlib.sha256(encoded).hexdigest()


def _workout_route_deletion_hash(route_ids: list[str]) -> str:
    content = {"deleted_route_ids": sorted(route_ids)}
    encoded = json.dumps(content, sort_keys=True, separators=(",", ":")).encode()
    return hashlib.sha256(encoded).hexdigest()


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
    completed = 0
    duplicates = 0
    deleted = 0

    try:
        if self_hosted and db.get(WorkspaceRecord, workspace_id) is None:
            db.add(WorkspaceRecord(id=workspace_id, created_at=received_at, label=None))
        db.flush()
        db.execute(
            update(WorkspaceRecord)
            .where(WorkspaceRecord.id == workspace_id)
            .values(label=WorkspaceRecord.label)
        )

        device = db.get(DeviceRecord, payload.device_id)
        if device is None:
            db.add(
                DeviceRecord(
                    device_id=payload.device_id,
                    first_seen_at=received_at,
                    last_seen_at=received_at,
                    app_version=app_version,
                )
            )
        else:
            device.last_seen_at = received_at
            device.app_version = app_version or device.app_version
        db.flush()

        workspace_device = db.get(WorkspaceDeviceRecord, (workspace_id, payload.device_id))
        if workspace_device is None:
            db.add(
                WorkspaceDeviceRecord(
                    workspace_id=workspace_id,
                    device_id=payload.device_id,
                    created_at=received_at,
                    last_seen_at=received_at,
                )
            )
        else:
            workspace_device.last_seen_at = received_at
        db.flush()

        if payload.route_id is not None:
            route_key = (workspace_id, payload.device_id, payload.route_id)
            part_key = (*route_key, export_id, payload.part)
            points = [
                {**point.model_dump(mode="json"), "t": _utc_datetime(point.t).isoformat()}
                for point in payload.points
            ]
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
                    HealthWorkoutRouteExportRecord.workspace_id == workspace_id,
                    HealthWorkoutRouteExportRecord.device_id == payload.device_id,
                    HealthWorkoutRouteExportRecord.route_id == payload.route_id,
                    HealthWorkoutRouteExportRecord.export_id == export_id,
                )
            ).one()
            if completed_export.receipt_count:
                expected_parts = completed_export.parts or completed_export.max_part
                if expected_parts != payload.parts:
                    raise WorkoutRouteConflictError("The number of parts cannot change within a completed export")
                completed_part = db.get(HealthWorkoutRouteExportRecord, part_key)
                if completed_part is None:
                    raise WorkoutRouteConflictError("A completed route export cannot accept additional parts")
                if completed_part.content_hash != part_hash:
                    raise WorkoutRouteConflictError("A route part cannot be replaced within the same export")
                duplicates += 1
            else:
                current_summary = db.execute(
                    select(HealthWorkoutRouteRecord.export_id, HealthWorkoutRouteRecord.export_started_at).where(
                        HealthWorkoutRouteRecord.workspace_id == workspace_id,
                        HealthWorkoutRouteRecord.device_id == payload.device_id,
                        HealthWorkoutRouteRecord.route_id == payload.route_id,
                    )
                ).one_or_none()
                if current_summary is not None and current_summary.export_id == export_id:
                    raise WorkoutRouteConflictError("A completed route export cannot accept additional parts")
                else:
                    parts_query = select(
                        HealthWorkoutRoutePartRecord.part,
                        HealthWorkoutRoutePartRecord.parts,
                        HealthWorkoutRoutePartRecord.workout_id,
                        HealthWorkoutRoutePartRecord.start_at,
                        HealthWorkoutRoutePartRecord.end_at,
                        HealthWorkoutRoutePartRecord.source_name,
                        HealthWorkoutRoutePartRecord.point_count,
                        HealthWorkoutRoutePartRecord.received_at,
                    ).where(
                        HealthWorkoutRoutePartRecord.workspace_id == workspace_id,
                        HealthWorkoutRoutePartRecord.device_id == payload.device_id,
                        HealthWorkoutRoutePartRecord.route_id == payload.route_id,
                        HealthWorkoutRoutePartRecord.export_id == export_id,
                    )
                    staged_parts = db.execute(parts_query.order_by(HealthWorkoutRoutePartRecord.part)).all()
                    if staged_parts and any(
                        staged.parts != payload.parts
                        or staged.workout_id != payload.workout_id
                        or _optional_utc_datetime(staged.start_at) != _optional_utc_datetime(payload.start_at)
                        or _optional_utc_datetime(staged.end_at) != _optional_utc_datetime(payload.end_at)
                        or staged.source_name != payload.source_name
                        for staged in staged_parts
                    ):
                        raise WorkoutRouteConflictError("All route parts must have matching metadata")

                    staged_part = next(
                        (staged for staged in staged_parts if staged.part == payload.part),
                        None,
                    )
                    if staged_part is None:
                        staged_point_count = _staged_route_point_count(
                            db,
                            staged_parts,
                            workspace_id=workspace_id,
                            device_id=payload.device_id,
                            route_id=payload.route_id,
                            export_id=export_id,
                        )
                        if staged_point_count + len(points) > MAX_WORKOUT_ROUTE_POINTS_PER_EXPORT:
                            raise WorkoutRoutePayloadTooLargeError(
                                f"A route export cannot exceed {MAX_WORKOUT_ROUTE_POINTS_PER_EXPORT} points"
                            )
                        staged_part = HealthWorkoutRoutePartRecord(
                            workspace_id=workspace_id,
                            device_id=payload.device_id,
                            route_id=payload.route_id,
                            export_id=export_id,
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
                        db.add(staged_part)
                    else:
                        stored_part = db.get(HealthWorkoutRoutePartRecord, part_key)
                        if stored_part is not None and stored_part.points == points:
                            duplicates += 1
                        else:
                            raise WorkoutRouteConflictError("A route part cannot be replaced within the same export")
                    db.flush()

                    staged_parts = db.execute(parts_query.order_by(HealthWorkoutRoutePartRecord.part)).all()
                    staged_point_count = _staged_route_point_count(
                        db,
                        staged_parts,
                        workspace_id=workspace_id,
                        device_id=payload.device_id,
                        route_id=payload.route_id,
                        export_id=export_id,
                    )
                    if staged_point_count > MAX_WORKOUT_ROUTE_POINTS_PER_EXPORT:
                        raise WorkoutRoutePayloadTooLargeError(
                            f"A route export cannot exceed {MAX_WORKOUT_ROUTE_POINTS_PER_EXPORT} points"
                        )
                    expected_parts = payload.parts
                    if len(staged_parts) == expected_parts and [part.part for part in staged_parts] == list(range(1, expected_parts + 1)):
                        export_started_at = min(_utc_datetime(part.received_at) for part in staged_parts)
                        completed_parts = db.scalars(
                            select(HealthWorkoutRoutePartRecord)
                            .where(
                                HealthWorkoutRoutePartRecord.workspace_id == workspace_id,
                                HealthWorkoutRoutePartRecord.device_id == payload.device_id,
                                HealthWorkoutRoutePartRecord.route_id == payload.route_id,
                                HealthWorkoutRoutePartRecord.export_id == export_id,
                            )
                            .order_by(HealthWorkoutRoutePartRecord.part)
                        ).all()
                        first_part = completed_parts[0]
                        should_publish = (
                            current_summary is None
                            or export_started_at > _utc_datetime(current_summary.export_started_at)
                        )
                        if should_publish:
                            route_points = [point for part in completed_parts for point in part.points]
                            point_start_at, point_end_at = _workout_route_bounds(route_points)
                            route_start_at = _optional_utc_datetime(first_part.start_at) or point_start_at
                            route_end_at = _optional_utc_datetime(first_part.end_at) or point_end_at
                            if route_end_at < route_start_at:
                                raise WorkoutRouteConflictError("Route bounds must be in chronological order")
                            current = db.get(HealthWorkoutRouteRecord, route_key)
                            if current is None:
                                current = HealthWorkoutRouteRecord(
                                    workspace_id=workspace_id,
                                    device_id=payload.device_id,
                                    route_id=payload.route_id,
                                    workout_id=payload.workout_id,
                                    start_at=route_start_at,
                                    end_at=route_end_at,
                                    source_name=first_part.source_name,
                                    points=route_points,
                                    export_id=export_id,
                                    export_started_at=export_started_at,
                                    updated_at=received_at,
                                )
                                db.add(current)
                            else:
                                current.workout_id = payload.workout_id
                                current.start_at = route_start_at
                                current.end_at = route_end_at
                                current.source_name = first_part.source_name
                                current.points = route_points
                                current.export_id = export_id
                                current.export_started_at = export_started_at
                                current.updated_at = received_at
                            completed += 1
                        for staged in completed_parts:
                            db.add(
                                HealthWorkoutRouteExportRecord(
                                    workspace_id=workspace_id,
                                    device_id=payload.device_id,
                                    route_id=payload.route_id,
                                    export_id=export_id,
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
                        db.flush()
                        db.query(HealthWorkoutRoutePartRecord).filter(
                            HealthWorkoutRoutePartRecord.workspace_id == workspace_id,
                            HealthWorkoutRoutePartRecord.device_id == payload.device_id,
                            HealthWorkoutRoutePartRecord.route_id == payload.route_id,
                            HealthWorkoutRoutePartRecord.export_id == export_id,
                        ).delete(synchronize_session=False)

        if payload.deleted_route_ids:
            deletion_key = (workspace_id, payload.device_id, export_id)
            deletion_hash = _workout_route_deletion_hash(payload.deleted_route_ids)
            deletion_receipt = db.get(HealthWorkoutRouteDeletionExportRecord, deletion_key)
            if deletion_receipt is not None:
                if deletion_receipt.content_hash != deletion_hash:
                    raise WorkoutRouteConflictError("A deletion export cannot be changed within the same export")
                duplicates += 1
            else:
                db.add(
                    HealthWorkoutRouteDeletionExportRecord(
                        workspace_id=workspace_id,
                        device_id=payload.device_id,
                        export_id=export_id,
                        content_hash=deletion_hash,
                        created_at=received_at,
                    )
                )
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

        db.commit()
    except Exception:
        db.rollback()
        raise

    return WorkoutRouteUploadResult(ok=True, completed=completed, duplicates=duplicates, deleted=deleted)


def _staged_route_point_count(
    db: Session,
    staged_parts: list[object],
    *,
    workspace_id: str,
    device_id: str,
    route_id: str,
    export_id: str,
) -> int:
    total = 0
    for staged in staged_parts:
        if staged.point_count is not None:
            total += staged.point_count
            continue
        points = db.scalar(
            select(HealthWorkoutRoutePartRecord.points).where(
                HealthWorkoutRoutePartRecord.workspace_id == workspace_id,
                HealthWorkoutRoutePartRecord.device_id == device_id,
                HealthWorkoutRoutePartRecord.route_id == route_id,
                HealthWorkoutRoutePartRecord.export_id == export_id,
                HealthWorkoutRoutePartRecord.part == staged.part,
            )
        )
        total += len(points or [])
    return total


def list_workout_routes(
    db: Session,
    *,
    workspace_id: str,
    workout_id: str,
    device_id: str | None = None,
) -> WorkoutRouteListResponse:
    stmt = select(HealthWorkoutRouteRecord).where(
        HealthWorkoutRouteRecord.workspace_id == workspace_id,
        HealthWorkoutRouteRecord.workout_id == workout_id,
    )
    if device_id:
        stmt = stmt.where(HealthWorkoutRouteRecord.device_id == device_id)
    records = db.scalars(
        stmt.order_by(HealthWorkoutRouteRecord.device_id, HealthWorkoutRouteRecord.route_id)
    ).all()
    return WorkoutRouteListResponse(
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


def _utc_datetime(value: datetime) -> datetime:
    return value.replace(tzinfo=timezone.utc) if value.tzinfo is None else value.astimezone(timezone.utc)


def _optional_utc_datetime(value: datetime | None) -> datetime | None:
    return _utc_datetime(value) if value is not None else None


def _workout_route_bounds(points: list[dict[str, object]]) -> tuple[datetime, datetime]:
    timestamps = [
        _utc_datetime(datetime.fromisoformat(str(point["t"]).replace("Z", "+00:00")))
        for point in points
    ]
    return min(timestamps), max(timestamps)


def list_metrics(
    db: Session,
    *,
    workspace_id: str,
    device_id: str | None = None,
    metric_type: str | None = None,
    start_at: datetime | None = None,
    end_at: datetime | None = None,
    limit: int = 100,
    offset: int = 0,
) -> MetricListResponse:
    stmt: Select[tuple[HealthMetricRecord]] = select(HealthMetricRecord).where(HealthMetricRecord.workspace_id == workspace_id)
    if device_id:
        stmt = stmt.where(HealthMetricRecord.device_id == device_id)
    if metric_type:
        stmt = stmt.where(HealthMetricRecord.type == metric_type)
    if start_at:
        stmt = stmt.where(HealthMetricRecord.start_at >= start_at)
    if end_at:
        stmt = stmt.where(HealthMetricRecord.end_at <= end_at)

    records = db.scalars(stmt.order_by(desc(HealthMetricRecord.start_at), HealthMetricRecord.device_id, HealthMetricRecord.id).limit(limit + 1).offset(offset)).all()
    has_more = len(records) > limit
    page_records = records[:limit]
    timezone_lookup = load_batch_timezones(db, page_records)
    return MetricListResponse(
        workspace_id=workspace_id,
        items=[metric_record_to_schema(record, timezone_lookup) for record in page_records],
        page=PageInfo(limit=limit, offset=offset, has_more=has_more),
    )


def list_metric_summary_items(
    db: Session,
    *,
    workspace_id: str,
    metric_type: str | None = None,
    start_at: datetime | None = None,
    end_at: datetime | None = None,
) -> list[HealthMetricOut]:
    stmt: Select[tuple[HealthMetricRecord]] = select(HealthMetricRecord).where(
        HealthMetricRecord.workspace_id == workspace_id
    )
    if metric_type:
        stmt = stmt.where(HealthMetricRecord.type == metric_type)
    if start_at:
        stmt = stmt.where(HealthMetricRecord.start_at >= start_at)
    if end_at:
        stmt = stmt.where(HealthMetricRecord.end_at <= end_at)

    records = db.scalars(stmt.order_by(desc(HealthMetricRecord.start_at))).all()
    timezone_lookup = load_batch_timezones(db, records)
    return [metric_record_to_schema(record, timezone_lookup) for record in records]


def list_workouts(
    db: Session,
    *,
    workspace_id: str,
    device_id: str | None = None,
    activity_type: str | None = None,
    start_at: datetime | None = None,
    end_at: datetime | None = None,
    limit: int = 100,
    offset: int = 0,
) -> WorkoutListResponse:
    stmt: Select[tuple[HealthWorkoutRecord]] = select(HealthWorkoutRecord).where(HealthWorkoutRecord.workspace_id == workspace_id)
    if device_id:
        stmt = stmt.where(HealthWorkoutRecord.device_id == device_id)
    if activity_type:
        stmt = stmt.where(HealthWorkoutRecord.activity_type == activity_type)
    if start_at:
        stmt = stmt.where(HealthWorkoutRecord.start_at >= start_at)
    if end_at:
        stmt = stmt.where(HealthWorkoutRecord.end_at <= end_at)

    records = db.scalars(stmt.order_by(desc(HealthWorkoutRecord.start_at), HealthWorkoutRecord.device_id, HealthWorkoutRecord.id).limit(limit + 1).offset(offset)).all()
    has_more = len(records) > limit
    page_records = records[:limit]
    timezone_lookup = load_batch_timezones(db, page_records)
    return WorkoutListResponse(
        workspace_id=workspace_id,
        items=[workout_record_to_schema(record, timezone_lookup) for record in page_records],
        page=PageInfo(limit=limit, offset=offset, has_more=has_more),
    )


def list_workout_summary_items(
    db: Session,
    *,
    workspace_id: str,
    start_at: datetime | None = None,
    end_at: datetime | None = None,
) -> list[HealthWorkoutOut]:
    stmt: Select[tuple[HealthWorkoutRecord]] = select(HealthWorkoutRecord).where(
        HealthWorkoutRecord.workspace_id == workspace_id
    )
    if start_at:
        stmt = stmt.where(HealthWorkoutRecord.start_at >= start_at)
    if end_at:
        stmt = stmt.where(HealthWorkoutRecord.end_at <= end_at)

    records = db.scalars(stmt.order_by(desc(HealthWorkoutRecord.start_at))).all()
    timezone_lookup = load_batch_timezones(db, records)
    return [workout_record_to_schema(record, timezone_lookup) for record in records]


def list_sync_batches(
    db: Session,
    *,
    workspace_id: str,
    device_id: str | None = None,
    start_at: datetime | None = None,
    end_at: datetime | None = None,
    limit: int = 100,
    offset: int = 0,
) -> SyncBatchListResponse:
    stmt: Select[tuple[SyncBatchRecord]] = select(SyncBatchRecord).where(SyncBatchRecord.workspace_id == workspace_id)
    if device_id:
        stmt = stmt.where(SyncBatchRecord.device_id == device_id)
    if start_at:
        stmt = stmt.where(SyncBatchRecord.date_range_end >= start_at)
    if end_at:
        stmt = stmt.where(SyncBatchRecord.date_range_start <= end_at)

    records = db.scalars(stmt.order_by(desc(SyncBatchRecord.received_at), SyncBatchRecord.export_id).limit(limit + 1).offset(offset)).all()
    has_more = len(records) > limit
    page_records = records[:limit]
    return SyncBatchListResponse(
        workspace_id=workspace_id,
        items=[sync_batch_record_to_schema(record) for record in page_records],
        page=PageInfo(limit=limit, offset=offset, has_more=has_more),
    )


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
        devices=[AgentDevice(device_id=device.device_id, label=device.label) for device in devices],
    )


def summarize_metric_items(items: list[HealthMetricOut]) -> list[MetricDailySummary]:
    grouped_by_device: dict[tuple[str, str, str, str], list[HealthMetricOut]] = defaultdict(list)
    for item in items:
        grouped_by_device[(item.local_date, item.type, item.unit, item.device_id)].append(item)

    grouped_values: dict[tuple[str, str, str], list[float]] = defaultdict(list)
    for (local_date, metric_type, unit, _), grouped_items in grouped_by_device.items():
        # The ID's device-calendar day need not match the day used for summary grouping.
        daily_aggregates = [
            item
            for item in grouped_items
            if item.metadata.get("aggregation") in ("daily_sum", "daily_average")
            and item.id[:-10] == f"healthkit:aggregate:{metric_type}:"
            and re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", item.id[-10:])
        ]
        grouped_values[(local_date, metric_type, unit)].extend(
            item.value for item in (daily_aggregates or grouped_items)
        )

    summaries = []
    for (local_date, metric_type, unit), values in sorted(grouped_values.items()):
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
    return summaries


def summarize_workout_items(items: list[HealthWorkoutOut]) -> list[WorkoutDailySummary]:
    grouped: dict[tuple[str, str], list[HealthWorkoutOut]] = defaultdict(list)
    for item in items:
        grouped[(item.local_date, item.activity_type)].append(item)

    summaries = []
    for (local_date, activity_type), workouts in sorted(grouped.items()):
        distance_values = [workout.distance_meters for workout in workouts if workout.distance_meters is not None]
        total_energy_values = [workout.total_energy_kcal for workout in workouts if workout.total_energy_kcal is not None]
        active_energy_values = [workout.active_energy_kcal for workout in workouts if workout.active_energy_kcal is not None]
        summaries.append(
            WorkoutDailySummary(
                local_date=local_date,
                activity_type=activity_type,
                workout_count=len(workouts),
                duration_minutes=sum(workout.duration_seconds for workout in workouts) / 60,
                distance_km=sum(distance_values) / 1000 if distance_values else None,
                total_energy_kcal=sum(total_energy_values) if total_energy_values else None,
                active_energy_kcal=sum(active_energy_values) if active_energy_values else None,
            )
        )
    return summaries


def load_batch_timezones(
    db: Session,
    records: list[HealthMetricRecord] | list[HealthWorkoutRecord],
) -> dict[tuple[str, str], str]:
    keys = {(record.workspace_id, record.export_id) for record in records}
    if not keys:
        return {}
    workspace_ids = {workspace_id for workspace_id, _ in keys}
    export_ids = {export_id for _, export_id in keys}
    rows = db.execute(
        select(SyncBatchRecord.workspace_id, SyncBatchRecord.export_id, SyncBatchRecord.timezone).where(
            SyncBatchRecord.workspace_id.in_(workspace_ids),
            SyncBatchRecord.export_id.in_(export_ids),
        )
    ).all()
    return {(workspace_id, export_id): batch_timezone for workspace_id, export_id, batch_timezone in rows}


def metric_record_to_schema(
    record: HealthMetricRecord,
    timezone_lookup: dict[tuple[str, str], str],
) -> HealthMetricOut:
    batch_timezone = timezone_lookup.get((record.workspace_id, record.export_id), "UTC")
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
    batch_timezone = timezone_lookup.get((record.workspace_id, record.export_id), "UTC")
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
    timestamp = timestamp if timestamp.tzinfo is not None else timestamp.replace(tzinfo=timezone.utc)
    try:
        local_timezone = ZoneInfo(batch_timezone)
    except ZoneInfoNotFoundError:
        local_timezone = timezone.utc
    return timestamp.astimezone(local_timezone).date().isoformat()
