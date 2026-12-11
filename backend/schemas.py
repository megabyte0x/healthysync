"""Request and response shapes of the HealthSync backend API.

Field names are the wire contract with the iOS app and agent clients, so they never change.
Every limit on a request field lives here as a named constant, because the schema is where
untrusted input is validated before any of our code relies on it.
"""

from __future__ import annotations

from datetime import datetime, timezone
from typing import Literal
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field, model_validator


JsonMetadata = dict[str, object]

# A whole route export, across all of its parts, holds at most this many points.
WORKOUT_ROUTE_POINTS_PER_EXPORT_MAX = 100_000
# One route upload request holds at most this many points.
WORKOUT_ROUTE_PART_POINTS_MAX = 2_000
# A route is split into at most this many parts, numbered from one.
WORKOUT_ROUTE_PARTS_MAX = 10_000
# One request deletes at most this many routes.
WORKOUT_ROUTE_DELETED_IDS_MAX = 2_000
# One sync request holds at most this many records, counting metrics, workouts and deletions
# together. It matches the hosted Worker's limit and is far above the 100 records that the app
# puts in one batch, so no app upload ever reaches it.
SYNC_PAYLOAD_RECORDS_MAX = 10_000
# These lengths match the columns that store the values.
DEVICE_ID_LENGTH_MAX = 128
ROUTE_TEXT_LENGTH_MAX = 256

assert WORKOUT_ROUTE_PART_POINTS_MAX <= WORKOUT_ROUTE_POINTS_PER_EXPORT_MAX
assert WORKOUT_ROUTE_PARTS_MAX >= 1


def _route_utc_datetime(value: datetime) -> datetime:
    if value.tzinfo is None:
        # A timestamp without a zone is read as UTC, as the app always sends UTC.
        return value.replace(tzinfo=timezone.utc)
    return value.astimezone(timezone.utc)


class SyncDateRange(BaseModel):
    start: datetime
    end: datetime


class HealthMetricIn(BaseModel):
    id: str
    type: str
    value: float
    unit: str
    start_at: datetime
    end_at: datetime
    source_name: str
    source_bundle_id: str | None = None
    metadata: JsonMetadata = Field(default_factory=dict)


class HealthWorkoutIn(BaseModel):
    id: str
    activity_type: str
    start_at: datetime
    end_at: datetime
    duration_seconds: float
    total_energy_kcal: float | None = None
    active_energy_kcal: float | None = None
    distance_meters: float | None = None
    source_name: str
    source_bundle_id: str | None = None
    metadata: JsonMetadata = Field(default_factory=dict)


class HealthWorkoutRoutePoint(BaseModel):
    t: datetime
    lat: float = Field(ge=-90, le=90, allow_inf_nan=False)
    lon: float = Field(ge=-180, le=180, allow_inf_nan=False)
    alt: float | None = Field(default=None, allow_inf_nan=False)
    h_acc: float | None = Field(default=None, ge=0, allow_inf_nan=False)
    v_acc: float | None = Field(default=None, ge=0, allow_inf_nan=False)
    speed: float | None = Field(default=None, ge=0, allow_inf_nan=False)
    course: float | None = Field(default=None, ge=0, le=360, allow_inf_nan=False)


class HealthWorkoutRouteIn(BaseModel):
    device_id: str = Field(min_length=1, max_length=DEVICE_ID_LENGTH_MAX)
    export_id: UUID
    route_id: str | None = Field(default=None, min_length=1, max_length=ROUTE_TEXT_LENGTH_MAX)
    workout_id: str | None = Field(default=None, min_length=1, max_length=ROUTE_TEXT_LENGTH_MAX)
    start_at: datetime | None = None
    end_at: datetime | None = None
    source_name: str | None = Field(
        default=None,
        min_length=1,
        max_length=ROUTE_TEXT_LENGTH_MAX,
    )
    part: int | None = Field(default=None, ge=1, le=WORKOUT_ROUTE_PARTS_MAX)
    parts: int | None = Field(default=None, ge=1, le=WORKOUT_ROUTE_PARTS_MAX)
    points: list[HealthWorkoutRoutePoint] = Field(
        default_factory=list,
        max_length=WORKOUT_ROUTE_PART_POINTS_MAX,
    )
    deleted_route_ids: list[str] = Field(
        default_factory=list,
        max_length=WORKOUT_ROUTE_DELETED_IDS_MAX,
    )

    @model_validator(mode="after")
    def validate_route_part(self) -> HealthWorkoutRouteIn:
        # Request bodies are untrusted, so every check here raises a validation error (422).
        if self.has_route_part():
            self.validate_route_part_fields()
        elif not self.deleted_route_ids:
            raise ValueError("A route part or at least one deleted route ID is required")
        if len(set(self.deleted_route_ids)) != len(self.deleted_route_ids):
            raise ValueError("deleted_route_ids must not contain duplicates")
        return self

    def has_route_part(self) -> bool:
        route_fields = (
            self.route_id,
            self.workout_id,
            self.start_at,
            self.end_at,
            self.source_name,
            self.part,
            self.parts,
        )
        for value in route_fields:
            if value is not None:
                return True
        return bool(self.points)

    def validate_route_part_fields(self) -> None:
        missing_message = "Route uploads require route_id, workout_id, part, parts, and points"
        if self.route_id is None:
            raise ValueError(missing_message)
        if self.workout_id is None:
            raise ValueError(missing_message)
        if self.part is None:
            raise ValueError(missing_message)
        if self.parts is None:
            raise ValueError(missing_message)
        if not self.points:
            raise ValueError(missing_message)
        if self.part > self.parts:
            raise ValueError("part must be between 1 and parts")
        if self.start_at is not None:
            if self.end_at is not None:
                end_at = _route_utc_datetime(self.end_at)
                start_at = _route_utc_datetime(self.start_at)
                if end_at < start_at:
                    raise ValueError("end_at must be greater than or equal to start_at")


class HealthRecordDeletionIn(BaseModel):
    id: str
    kind: Literal["metric", "workout"]


class SyncPayloadIn(BaseModel):
    device_id: str
    export_id: UUID
    generated_at: datetime
    timezone: str
    source: str
    schema_version: int
    date_range: SyncDateRange
    # Each list is bounded on its own while it is read; the route then checks their total.
    metrics: list[HealthMetricIn] = Field(
        default_factory=list, max_length=SYNC_PAYLOAD_RECORDS_MAX
    )
    workouts: list[HealthWorkoutIn] = Field(
        default_factory=list, max_length=SYNC_PAYLOAD_RECORDS_MAX
    )
    deletions: list[HealthRecordDeletionIn] = Field(
        default_factory=list, max_length=SYNC_PAYLOAD_RECORDS_MAX
    )

    def records_count(self) -> int:
        count = len(self.metrics) + len(self.workouts) + len(self.deletions)
        assert count >= 0
        assert count <= 3 * SYNC_PAYLOAD_RECORDS_MAX
        return count


class UploadResult(BaseModel):
    ok: bool
    received: int
    duplicates: int
    deleted: int = 0


class WorkoutRouteUploadResult(BaseModel):
    ok: bool
    completed: int
    duplicates: int
    deleted: int


class HostedWorkspaceCreate(BaseModel):
    label: str | None = None


class HostedWorkspaceResponse(BaseModel):
    workspace_id: str
    backend_url: str
    ingest_token: str
    agent_endpoint: str
    agent_token: str


class HostedAgentTokenResponse(BaseModel):
    workspace_id: str
    agent_endpoint: str
    agent_token: str


class AgentRange(BaseModel):
    model_config = ConfigDict(populate_by_name=True)

    from_at: datetime | None = Field(default=None, alias="from")
    to: datetime | None = None


class PageInfo(BaseModel):
    limit: int
    offset: int
    has_more: bool


class AgentDevice(BaseModel):
    device_id: str
    label: str | None


class AgentCatalog(BaseModel):
    metric_types: list[str]
    activity_types: list[str]
    timezones: list[str]
    devices: list[AgentDevice]


class HealthMetricOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: str
    device_id: str
    type: str
    value: float
    unit: str
    start_at: datetime
    end_at: datetime
    timezone: str
    local_date: str
    source_name: str
    source_bundle_id: str | None
    metadata: JsonMetadata
    export_id: str


class HealthWorkoutOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: str
    device_id: str
    activity_type: str
    start_at: datetime
    end_at: datetime
    timezone: str
    local_date: str
    duration_seconds: float
    total_energy_kcal: float | None
    active_energy_kcal: float | None
    distance_meters: float | None
    source_name: str
    source_bundle_id: str | None
    metadata: JsonMetadata
    export_id: str


class HealthWorkoutRouteOut(BaseModel):
    device_id: str
    route_id: str
    workout_id: str
    start_at: datetime
    end_at: datetime
    source_name: str | None
    points: list[HealthWorkoutRoutePoint]
    export_id: str


class WorkoutRouteListResponse(BaseModel):
    workspace_id: str
    workout_id: str
    items: list[HealthWorkoutRouteOut]


class SyncBatchOut(BaseModel):
    export_id: str
    device_id: str
    generated_at: datetime
    received_at: datetime
    schema_version: int
    timezone: str
    source: str
    date_range_start: datetime
    date_range_end: datetime
    metrics_count: int
    workouts_count: int


class MetricListResponse(BaseModel):
    workspace_id: str
    items: list[HealthMetricOut]
    page: PageInfo


class WorkoutListResponse(BaseModel):
    workspace_id: str
    items: list[HealthWorkoutOut]
    page: PageInfo


class SyncBatchListResponse(BaseModel):
    workspace_id: str
    items: list[SyncBatchOut]
    page: PageInfo


class MetricDailySummary(BaseModel):
    local_date: str
    type: str
    unit: str
    sample_count: int
    total_value: float
    average_value: float
    minimum_value: float
    maximum_value: float


class WorkoutDailySummary(BaseModel):
    local_date: str
    activity_type: str
    workout_count: int
    duration_minutes: float
    distance_km: float | None
    total_energy_kcal: float | None
    active_energy_kcal: float | None


class AgentHealthDataResponse(BaseModel):
    agent_schema_version: int
    workspace_id: str
    range: AgentRange
    page: PageInfo
    catalog: AgentCatalog
    metrics: list[HealthMetricOut]
    workouts: list[HealthWorkoutOut]
    syncs: list[SyncBatchOut]
    metric_daily_summaries: list[MetricDailySummary]
    workout_daily_summaries: list[WorkoutDailySummary]
