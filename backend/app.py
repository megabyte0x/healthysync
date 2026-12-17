"""The FastAPI application for the self-hosted and hosted HealthSync backend.

`create_app` is the entry point. It owns the settings and the session factory, builds the
request dependencies once, and then registers each group of routes with a helper. The helpers
only declare routes: every database decision lives in `repository.py`, and every bearer-token
decision lives in `auth.py`.
"""

from __future__ import annotations

from asyncio import to_thread, wait_for
from collections.abc import Callable, Generator
from dataclasses import dataclass
from datetime import datetime
import secrets
from threading import Lock
from typing import Annotated, Any

from fastapi import Depends, FastAPI, Header, HTTPException, Query, Response, status
from sqlalchemy.orm import Session, sessionmaker

from . import repository as sql_repository
from .auth import (
    AuthContext,
    bearer_token,
    invalid_bearer_token_error,
    resolve_agent_auth,
    resolve_sync_auth,
)
from .config import Settings
from .database import create_engine_for_url, create_session_factory
from .repository import (
    list_workout_routes,
    persist_workout_route_part,
    provision_hosted_workspace,
    readiness_check,
    reset_hosted_workspace,
    rotate_hosted_agent_token,
    summarize_metric_items,
    summarize_workout_items,
    WorkoutRouteConflictError,
    WorkoutRoutePayloadTooLargeError,
)
from .schemas import (
    AgentHealthDataResponse,
    AgentRange,
    HostedAgentTokenResponse,
    HostedWorkspaceCreate,
    HostedWorkspaceResponse,
    MetricListResponse,
    SyncBatchListResponse,
    SYNC_PAYLOAD_RECORDS_MAX,
    SyncPayloadIn,
    UploadResult,
    WorkoutListResponse,
    HealthWorkoutRouteIn,
    WorkoutRouteListResponse,
    WorkoutRouteUploadResult,
)

# The agent response shape is a contract with agent clients; bump it only with a new shape.
AGENT_SCHEMA_VERSION = 2
# Route uploads that exceed the per-export point limit answer 413 Payload Too Large.
ROUTE_PAYLOAD_TOO_LARGE_STATUS_CODE = 413
# Sync uploads with more records than one request may hold answer 413, as the hosted Worker does.
SYNC_PAYLOAD_TOO_LARGE_STATUS_CODE = 413
# Offsets start at zero; a negative offset is a client error that FastAPI rejects with 422.
PAGE_OFFSET_MIN = 0
# A page always holds at least one item, so `limit=0` is rejected with 422.
PAGE_LIMIT_MIN = 1
READINESS_TIMEOUT_SECONDS = 2.5


@dataclass(frozen=True)
class AppDependencies:
    """The FastAPI dependencies shared by every route of one application.

    FastAPI caches a dependency per request by the identity of its callable, so every route must
    use these exact callables. Then an auth dependency and its route share one database session.
    """

    repository: Any
    get_db: Callable[[], Generator[Session]]
    require_self_hosted_auth: Callable[..., AuthContext]
    require_sync_auth: Callable[..., AuthContext]
    require_agent_auth: Callable[..., AuthContext]


def create_app(
    settings: Settings | None = None,
    *,
    session_factory: sessionmaker[Session] | None = None,
    storage_adapter: Any = None,
    request_dependencies: list[Any] | None = None,
) -> FastAPI:
    settings = settings or Settings.from_env()
    if storage_adapter is not None:
        session_factory = storage_adapter.session
    if session_factory is None:
        engine = create_engine_for_url(settings.database_url)
        session_factory = create_session_factory(engine)
    assert session_factory is not None, "A session factory is required to serve requests."
    assert settings.default_page_size >= PAGE_LIMIT_MIN, "The default page must hold an item."
    assert settings.default_page_size <= settings.max_page_size, "The default page is too large."

    app = FastAPI(
        title="HealthSync Backend", version="1.0.0", dependencies=request_dependencies
    )
    dependencies = create_app_dependencies(settings, session_factory, storage_adapter)

    create_app_register_status_routes(app, session_factory)
    create_app_register_hosted_routes(app, settings, dependencies)
    create_app_register_upload_routes(app, dependencies)
    create_app_register_self_hosted_read_routes(app, settings, dependencies)
    create_app_register_self_hosted_route_and_sync_routes(app, settings, dependencies)
    create_app_register_agent_routes(app, settings, dependencies)
    create_app_register_agent_sync_routes(app, settings, dependencies)
    return app


def create_app_dependencies(
    settings: Settings,
    session_factory: sessionmaker[Session],
    storage_adapter: Any = None,
) -> AppDependencies:
    def require_self_hosted_auth(
        authorization: Annotated[str | None, Header()] = None,
    ) -> AuthContext:
        if storage_adapter is not None:
            return storage_adapter.resolve_auth(authorization, "agent_read")
        token = bearer_token(authorization)
        token_bytes = token.encode("utf-8")
        api_token_bytes = settings.api_token.encode("utf-8")
        # Compare in constant time so that response timing does not leak the token.
        if not secrets.compare_digest(token_bytes, api_token_bytes):
            raise invalid_bearer_token_error()
        return AuthContext(
            workspace_id=settings.self_hosted_workspace_id,
            token_kind="self_hosted",
            self_hosted=True,
        )

    def get_db() -> Generator[Session]:
        session = session_factory()
        try:
            yield session
        finally:
            session.close()

    def require_sync_auth(
        authorization: Annotated[str | None, Header()] = None,
        db: Session = Depends(get_db),
    ) -> AuthContext:
        if storage_adapter is not None:
            return storage_adapter.resolve_auth(authorization, "ingest")
        return resolve_sync_auth(db, settings, authorization)

    def require_agent_auth(
        authorization: Annotated[str | None, Header()] = None,
        db: Session = Depends(get_db),
    ) -> AuthContext:
        if storage_adapter is not None:
            return storage_adapter.resolve_auth(authorization, "agent_read")
        return resolve_agent_auth(db, settings, authorization)

    return AppDependencies(
        repository=storage_adapter if storage_adapter is not None else sql_repository,
        get_db=get_db,
        require_self_hosted_auth=require_self_hosted_auth,
        require_sync_auth=require_sync_auth,
        require_agent_auth=require_agent_auth,
    )


def page_limit_query(settings: Settings) -> Any:
    """Return a fresh `limit` query parameter bounded by the configured page sizes."""
    assert settings.max_page_size >= PAGE_LIMIT_MIN, "The page size limit must allow an item."
    return Query(
        default=settings.default_page_size,
        ge=PAGE_LIMIT_MIN,
        le=settings.max_page_size,
    )


def page_offset_query() -> Any:
    """Return a fresh `offset` query parameter that starts at zero."""
    return Query(default=0, ge=PAGE_OFFSET_MIN)


def require_hosted_workspace(settings: Settings, auth: AuthContext) -> None:
    """Reject hosted-only operations when hosting is off or the caller is self-hosted."""
    if not settings.hosted_provisioning_enabled:
        raise invalid_bearer_token_error()
    if auth.self_hosted:
        raise invalid_bearer_token_error()


def create_app_register_status_routes(
    app: FastAPI, session_factory: sessionmaker[Session]
) -> None:
    probe_lock = Lock()

    def probe() -> bool:
        # A timed-out caller may leave a driver call running; allow only one probe at a time.
        if not probe_lock.acquire(blocking=False):
            return False
        try:
            with session_factory() as db:
                return readiness_check(db)
        finally:
            probe_lock.release()

    @app.get("/health")
    def health() -> dict[str, bool]:
        return {"ok": True}

    @app.get("/ready")
    async def ready(response: Response) -> dict[str, bool]:
        try:
            ok = await wait_for(to_thread(probe), timeout=READINESS_TIMEOUT_SECONDS)
        except TimeoutError:
            ok = False
        if not ok:
            response.status_code = status.HTTP_503_SERVICE_UNAVAILABLE
        return {"ok": ok}


def create_app_register_hosted_routes(
    app: FastAPI,
    settings: Settings,
    dependencies: AppDependencies,
) -> None:
    @app.post("/api/hosted/workspaces", response_model=HostedWorkspaceResponse)
    def hosted_workspaces(
        payload: HostedWorkspaceCreate,
        db: Session = Depends(dependencies.get_db),
    ) -> HostedWorkspaceResponse:
        # A backend without hosting hides the route entirely, so it answers 404, not 403.
        if not settings.hosted_provisioning_enabled:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Not found")
        return provision_hosted_workspace(db, settings, payload.label)

    @app.post("/api/hosted/workspaces/reset", response_model=HostedWorkspaceResponse)
    def hosted_workspaces_reset(
        payload: HostedWorkspaceCreate,
        auth: AuthContext = Depends(dependencies.require_sync_auth),
        db: Session = Depends(dependencies.get_db),
    ) -> HostedWorkspaceResponse:
        require_hosted_workspace(settings, auth)
        return reset_hosted_workspace(db, settings, auth.workspace_id, payload.label)

    @app.post("/api/hosted/agent-token", response_model=HostedAgentTokenResponse)
    def hosted_agent_token(
        auth: AuthContext = Depends(dependencies.require_sync_auth),
        db: Session = Depends(dependencies.get_db),
    ) -> HostedAgentTokenResponse:
        require_hosted_workspace(settings, auth)
        response = rotate_hosted_agent_token(db, settings, auth.workspace_id)
        assert response.workspace_id == auth.workspace_id
        return response


def create_app_register_upload_routes(app: FastAPI, dependencies: AppDependencies) -> None:
    @app.post("/api/apple-health/sync", response_model=UploadResult)
    def apple_health_sync(
        payload: SyncPayloadIn,
        auth: AuthContext = Depends(dependencies.require_sync_auth),
        db: Session = Depends(dependencies.get_db),
        x_app_version: Annotated[str | None, Header(alias="X-App-Version")] = None,
    ) -> UploadResult:
        if payload.records_count() > SYNC_PAYLOAD_RECORDS_MAX:
            raise HTTPException(
                status_code=SYNC_PAYLOAD_TOO_LARGE_STATUS_CODE,
                detail="Too many records",
            )
        result = dependencies.repository.persist_sync_payload(
            db,
            payload,
            x_app_version,
            auth.workspace_id,
            self_hosted=auth.self_hosted,
        )
        assert result.ok
        assert result.duplicates <= result.received
        return result

    @app.post("/api/apple-health/routes", response_model=WorkoutRouteUploadResult)
    def apple_health_routes(
        payload: HealthWorkoutRouteIn,
        auth: AuthContext = Depends(dependencies.require_sync_auth),
        db: Session = Depends(dependencies.get_db),
        x_app_version: Annotated[str | None, Header(alias="X-App-Version")] = None,
    ) -> WorkoutRouteUploadResult:
        try:
            return persist_workout_route_part(
                db,
                payload,
                auth.workspace_id,
                x_app_version,
                self_hosted=auth.self_hosted,
            )
        except WorkoutRoutePayloadTooLargeError as error:
            raise HTTPException(
                status_code=ROUTE_PAYLOAD_TOO_LARGE_STATUS_CODE,
                detail=str(error),
            ) from error
        except WorkoutRouteConflictError as error:
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail=str(error),
            ) from error


def create_app_register_self_hosted_read_routes(
    app: FastAPI,
    settings: Settings,
    dependencies: AppDependencies,
) -> None:
    @app.get("/api/apple-health/metrics", response_model=MetricListResponse)
    def apple_health_metrics(
        auth: AuthContext = Depends(dependencies.require_self_hosted_auth),
        db: Session = Depends(dependencies.get_db),
        device_id: str | None = None,
        metric_type: str | None = Query(default=None, alias="type"),
        start_at: datetime | None = None,
        end_at: datetime | None = None,
        limit: int = page_limit_query(settings),
        offset: int = page_offset_query(),
    ) -> MetricListResponse:
        return dependencies.repository.list_metrics(
            db,
            workspace_id=auth.workspace_id,
            device_id=device_id,
            metric_type=metric_type,
            start_at=start_at,
            end_at=end_at,
            limit=limit,
            offset=offset,
        )

    @app.get("/api/apple-health/workouts", response_model=WorkoutListResponse)
    def apple_health_workouts(
        auth: AuthContext = Depends(dependencies.require_self_hosted_auth),
        db: Session = Depends(dependencies.get_db),
        device_id: str | None = None,
        activity_type: str | None = None,
        start_at: datetime | None = None,
        end_at: datetime | None = None,
        limit: int = page_limit_query(settings),
        offset: int = page_offset_query(),
    ) -> WorkoutListResponse:
        return dependencies.repository.list_workouts(
            db,
            workspace_id=auth.workspace_id,
            device_id=device_id,
            activity_type=activity_type,
            start_at=start_at,
            end_at=end_at,
            limit=limit,
            offset=offset,
        )


def create_app_register_self_hosted_route_and_sync_routes(
    app: FastAPI,
    settings: Settings,
    dependencies: AppDependencies,
) -> None:
    @app.get(
        "/api/apple-health/workouts/{workout_id}/route",
        response_model=WorkoutRouteListResponse,
    )
    def apple_health_workout_routes(
        workout_id: str,
        auth: AuthContext = Depends(dependencies.require_self_hosted_auth),
        db: Session = Depends(dependencies.get_db),
        device_id: str | None = None,
    ) -> WorkoutRouteListResponse:
        return list_workout_routes(
            db,
            workspace_id=auth.workspace_id,
            workout_id=workout_id,
            device_id=device_id,
        )

    @app.get("/api/apple-health/syncs", response_model=SyncBatchListResponse)
    def apple_health_syncs(
        auth: AuthContext = Depends(dependencies.require_self_hosted_auth),
        db: Session = Depends(dependencies.get_db),
        device_id: str | None = None,
        limit: int = page_limit_query(settings),
        offset: int = page_offset_query(),
    ) -> SyncBatchListResponse:
        return dependencies.repository.list_sync_batches(
            db,
            workspace_id=auth.workspace_id,
            device_id=device_id,
            limit=limit,
            offset=offset,
        )


def create_app_register_agent_routes(
    app: FastAPI,
    settings: Settings,
    dependencies: AppDependencies,
) -> None:
    @app.get("/api/agent/metrics", response_model=MetricListResponse)
    def agent_metrics(
        auth: AuthContext = Depends(dependencies.require_agent_auth),
        db: Session = Depends(dependencies.get_db),
        metric_type: str | None = Query(default=None, alias="type"),
        from_at: datetime | None = Query(default=None, alias="from"),
        to: datetime | None = None,
        limit: int = page_limit_query(settings),
        offset: int = page_offset_query(),
    ) -> MetricListResponse:
        return dependencies.repository.list_metrics(
            db,
            workspace_id=auth.workspace_id,
            metric_type=metric_type,
            start_at=from_at,
            end_at=to,
            limit=limit,
            offset=offset,
        )

    @app.get("/api/agent/workouts", response_model=WorkoutListResponse)
    def agent_workouts(
        auth: AuthContext = Depends(dependencies.require_agent_auth),
        db: Session = Depends(dependencies.get_db),
        activity_type: str | None = None,
        from_at: datetime | None = Query(default=None, alias="from"),
        to: datetime | None = None,
        limit: int = page_limit_query(settings),
        offset: int = page_offset_query(),
    ) -> WorkoutListResponse:
        return dependencies.repository.list_workouts(
            db,
            workspace_id=auth.workspace_id,
            activity_type=activity_type,
            start_at=from_at,
            end_at=to,
            limit=limit,
            offset=offset,
        )


def create_app_register_agent_sync_routes(
    app: FastAPI,
    settings: Settings,
    dependencies: AppDependencies,
) -> None:
    @app.get("/api/agent/syncs", response_model=SyncBatchListResponse)
    def agent_syncs(
        auth: AuthContext = Depends(dependencies.require_agent_auth),
        db: Session = Depends(dependencies.get_db),
        device_id: str | None = None,
        limit: int = page_limit_query(settings),
        offset: int = page_offset_query(),
    ) -> SyncBatchListResponse:
        return dependencies.repository.list_sync_batches(
            db,
            workspace_id=auth.workspace_id,
            device_id=device_id,
            limit=limit,
            offset=offset,
        )

    @app.get("/api/agent/health-data", response_model=AgentHealthDataResponse)
    def agent_health_data(
        auth: AuthContext = Depends(dependencies.require_agent_auth),
        db: Session = Depends(dependencies.get_db),
        metric_type: str | None = Query(default=None, alias="type"),
        from_at: datetime | None = Query(default=None, alias="from"),
        to: datetime | None = None,
        limit: int = page_limit_query(settings),
        offset: int = page_offset_query(),
    ) -> AgentHealthDataResponse:
        return agent_health_data_response(
            db,
            repository=dependencies.repository,
            workspace_id=auth.workspace_id,
            metric_type=metric_type,
            from_at=from_at,
            to=to,
            limit=limit,
            offset=offset,
        )


def agent_health_data_response(
    db: Session,
    *,
    repository: Any = sql_repository,
    workspace_id: str,
    metric_type: str | None,
    from_at: datetime | None,
    to: datetime | None,
    limit: int,
    offset: int,
) -> AgentHealthDataResponse:
    """Combine one page of every record kind with whole-range daily summaries for agents."""
    assert limit >= PAGE_LIMIT_MIN
    assert offset >= PAGE_OFFSET_MIN

    if repository is not sql_repository:
        return repository.health_data(
            workspace_id, metric_type, from_at, to, limit, offset, AGENT_SCHEMA_VERSION
        )

    metrics, workouts, syncs = agent_health_data_pages(
        db,
        workspace_id=workspace_id,
        metric_type=metric_type,
        from_at=from_at,
        to=to,
        limit=limit,
        offset=offset,
    )
    metric_summary_items = sql_repository.list_metric_summary_items(
        db,
        workspace_id=workspace_id,
        metric_type=metric_type,
        start_at=from_at,
        end_at=to,
    )
    workout_summary_items = sql_repository.list_workout_summary_items(
        db,
        workspace_id=workspace_id,
        start_at=from_at,
        end_at=to,
    )
    # The combined page has more when any of its lists has more.
    has_more = metrics.page.has_more or workouts.page.has_more or syncs.page.has_more
    return AgentHealthDataResponse(
        agent_schema_version=AGENT_SCHEMA_VERSION,
        workspace_id=workspace_id,
        range=AgentRange(from_at=from_at, to=to),
        page=metrics.page.model_copy(update={"has_more": has_more}),
        catalog=repository.get_agent_catalog(db, workspace_id),
        metrics=metrics.items,
        workouts=workouts.items,
        syncs=syncs.items,
        metric_daily_summaries=summarize_metric_items(metric_summary_items),
        workout_daily_summaries=summarize_workout_items(workout_summary_items),
    )


def agent_health_data_pages(
    db: Session,
    *,
    workspace_id: str,
    metric_type: str | None,
    from_at: datetime | None,
    to: datetime | None,
    limit: int,
    offset: int,
) -> tuple[MetricListResponse, WorkoutListResponse, SyncBatchListResponse]:
    """Read the same page window of metrics, workouts and sync batches."""
    metrics = sql_repository.list_metrics(
        db,
        workspace_id=workspace_id,
        metric_type=metric_type,
        start_at=from_at,
        end_at=to,
        limit=limit,
        offset=offset,
    )
    workouts = sql_repository.list_workouts(
        db,
        workspace_id=workspace_id,
        start_at=from_at,
        end_at=to,
        limit=limit,
        offset=offset,
    )
    syncs = sql_repository.list_sync_batches(
        db,
        workspace_id=workspace_id,
        start_at=from_at,
        end_at=to,
        limit=limit,
        offset=offset,
    )
    # The three lists share one page window, so the window must agree before it is merged.
    assert metrics.page.limit == limit
    assert workouts.page.limit == limit
    assert syncs.page.limit == limit
    assert metrics.page.offset == offset
    assert workouts.page.offset == offset
    assert syncs.page.offset == offset
    return metrics, workouts, syncs
