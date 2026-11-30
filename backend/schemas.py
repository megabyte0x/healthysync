from __future__ import annotations

from datetime import datetime, timezone
from typing import Literal
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field, model_validator


JsonMetadata = dict[str, object]
MAX_WORKOUT_ROUTE_POINTS_PER_EXPORT = 100_000


def _route_utc_datetime(value: datetime) -> datetime:
    return value.replace(tzinfo=timezone.utc) if value.tzinfo is None else value.astimezone(timezone.utc)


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
    device_id: str = Field(min_length=1, max_length=128)
    export_id: UUID
    route_id: str | None = Field(default=None, min_length=1, max_length=256)
    workout_id: str | None = Field(default=None, min_length=1, max_length=256)
    start_at: datetime | None = None
    end_at: datetime | None = None
    source_name: str | None = Field(default=None, min_length=1, max_length=256)
    part: int | None = Field(default=None, ge=1, le=10_000)
    parts: int | None = Field(default=None, ge=1, le=10_000)
    points: list[HealthWorkoutRoutePoint] = Field(default_factory=list, max_length=2_000)
    deleted_route_ids: list[str] = Field(default_factory=list, max_length=2_000)

    @model_validator(mode="after")
    def validate_route_part(self) -> HealthWorkoutRouteIn:
        route_fields = (self.route_id, self.workout_id, self.start_at, self.end_at, self.source_name, self.part, self.parts)
        has_route_part = any(value is not None for value in route_fields) or bool(self.points)
        if has_route_part:
            if self.route_id is None or self.workout_id is None or self.part is None or self.parts is None or not self.points:
                raise ValueError("Route uploads require route_id, workout_id, part, parts, and points")
            if self.part is None or self.parts is None or self.part > self.parts:
                raise ValueError("part must be between 1 and parts")
            if self.start_at is not None and self.end_at is not None and _route_utc_datetime(self.end_at) < _route_utc_datetime(self.start_at):
                raise ValueError("end_at must be greater than or equal to start_at")
        elif not self.deleted_route_ids:
            raise ValueError("A route part or at least one deleted route ID is required")
        if len(set(self.deleted_route_ids)) != len(self.deleted_route_ids):
            raise ValueError("deleted_route_ids must not contain duplicates")
        return self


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
    metrics: list[HealthMetricIn] = Field(default_factory=list)
    workouts: list[HealthWorkoutIn] = Field(default_factory=list)
    deletions: list[HealthRecordDeletionIn] = Field(default_factory=list)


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
