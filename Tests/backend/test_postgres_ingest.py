"""Ingest contract tests using a fresh PostgreSQL container with synthetic data only."""

from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
from datetime import datetime, timedelta, timezone
from hashlib import sha256
from itertools import count
import json
from os import environ
from pathlib import Path
import secrets
from shutil import which
from statistics import median, quantiles
from subprocess import DEVNULL, run
from threading import Barrier
from time import perf_counter, sleep
from uuid import UUID

from alembic import command
from alembic.config import Config
from fastapi.testclient import TestClient
import pytest
from sqlalchemy import event, select, text
from sqlalchemy.engine import Engine, URL
from sqlalchemy.exc import OperationalError

from backend import repository
from backend.app import create_app
from backend.config import Settings
from backend.database import create_engine_for_url, create_session_factory
from backend.models import (
    DeviceRecord,
    HealthMetricRecord,
    HealthWorkoutRecord,
    SyncBatchRecord,
    WorkspaceDeviceRecord,
    WorkspaceRecord,
)
from test_backend_api import SYNC_PATH, sample_payload


HEADERS = {"Authorization": "Bearer synthetic-ingest-token"}
DB_IMAGE = "postgres:16-alpine"


@pytest.fixture(scope="module")
def postgres():
    if which("docker") is None or run(
        ["docker", "info"], stdout=DEVNULL, stderr=DEVNULL, timeout=10
    ).returncode:
        pytest.skip("Disposable Postgres tests need Docker")

    password = secrets.token_hex(16)
    args = [
        "docker", "run", "--detach", "--rm", "--publish", "127.0.0.1::5432",
        "--env", "POSTGRES_PASSWORD", DB_IMAGE,
    ]
    container = run(
        args, env={**environ, "POSTGRES_PASSWORD": password},
        capture_output=True, text=True, check=True, timeout=180,
    ).stdout.strip()
    try:
        port = run(
            ["docker", "port", container, "5432/tcp"],
            capture_output=True, text=True, check=True, timeout=10,
        ).stdout.strip().rsplit(":", 1)[1]
        url = URL.create(
            "postgresql+psycopg", username="postgres", password=password,
            host="127.0.0.1", port=int(port), database="postgres",
            query={"connect_timeout": "2"},
        ).render_as_string(hide_password=False)
        engine = create_engine_for_url(url)
        try:
            migrate_postgres(engine, url)
            yield engine, url
        finally:
            engine.dispose()
    finally:
        run(["docker", "stop", "--time", "1", container], check=True, timeout=15, stdout=DEVNULL)


def migrate_postgres(engine: Engine, url: str) -> None:
    deadline = perf_counter() + 30
    while True:
        try:
            with engine.connect() as connection:
                connection.execute(text("SELECT 1"))
            break
        except OperationalError:
            if perf_counter() >= deadline:
                raise
            sleep(0.2)
    config = Config("alembic.ini")
    config.set_main_option("sqlalchemy.url", url)
    with pytest.MonkeyPatch.context() as patch:
        patch.setenv("DATABASE_URL", url)
        command.upgrade(config, "head")


@pytest.fixture
def pg_client(postgres):
    engine, url = postgres
    with engine.begin() as connection:
        connection.execute(text("TRUNCATE workspaces, devices CASCADE"))
    app = create_app(
        Settings(
            database_url=url,
            api_token=HEADERS["Authorization"].removeprefix("Bearer "),
            token_hash_secret="synthetic-ingest-hash-secret",
            hosted_provisioning_enabled=True,
            hosted_public_base_url="https://synthetic.example.test",
        ),
        session_factory=create_session_factory(engine),
    )
    with TestClient(app, raise_server_exceptions=False) as client:
        yield client, engine


def post(client: TestClient, payload: dict, expected: int, headers=HEADERS) -> dict:
    response = client.post(SYNC_PATH, headers=headers, json=payload)
    assert response.status_code == expected, response.text
    return response.json() if expected == 200 else {}


def payload_for(number: int, per_kind: int = 1) -> dict:
    payload = sample_payload(str(UUID(int=number)))
    for kind in ("metrics", "workouts"):
        sample = payload[kind][0]
        payload[kind] = [
            dict(sample, id=f"healthkit:{number}-{kind}-{index}") for index in range(per_kind)
        ]
    return payload


def all_rows(engine: Engine, model) -> list[dict]:
    table = model.__table__
    with engine.connect() as connection:
        result = connection.execute(select(table).order_by(*table.primary_key.columns))
        return [dict(row) for row in result.mappings()]


def test_mixed_upsert_repeated_existing_and_delete_replace(pg_client) -> None:
    client, engine = pg_client
    original = payload_for(1)
    assert post(client, original, 200) == result(2, 0, 0)
    patch = deepcopy(original)
    patch["export_id"] = str(UUID(int=2))
    metric, workout = original["metrics"][0], original["workouts"][0]
    patch["metrics"] = [dict(metric, value=2), dict(metric, value=5, metadata={"new": "yes"})]
    patch["workouts"] = [dict(workout, distance_meters=None, active_energy_kcal=155)]
    patch["deletions"] = [{"id": workout["id"], "kind": "workout"}] * 2
    assert post(client, patch, 200) == result(3, 2, 1)
    assert post(client, patch, 200) == result(3, 2, 1)
    [metric_row] = all_rows(engine, HealthMetricRecord)
    [workout_row] = all_rows(engine, HealthWorkoutRecord)
    assert (metric_row["value"], metric_row["metadata"]) == (5, {"new": "yes"})
    assert workout_row["distance_meters"] is None
    assert workout_row["active_energy_kcal"] == 155
    assert metric_row["export_id"] == workout_row["export_id"] == patch["export_id"]
    assert len(all_rows(engine, SyncBatchRecord)) == 2


def test_rejects_fresh_repeated_id_and_rolls_back_deletions(pg_client) -> None:
    client, engine = pg_client
    original = payload_for(1)
    assert post(client, original, 200) == result(2, 0, 0)
    snapshot = ingest_state(engine)
    invalid = payload_for(2)
    invalid["workouts"] *= 2
    invalid["deletions"] = [{"id": original["metrics"][0]["id"], "kind": "metric"}]
    post(client, invalid, 500)
    assert ingest_state(engine) == snapshot


def test_empty_postgres_upload_checks_in_without_creating_a_batch(pg_client) -> None:
    client, engine = pg_client
    payload = dict(payload_for(1), metrics=[], workouts=[])
    assert post(client, payload, 200, {**HEADERS, "X-App-Version": "1.0"}) == result(0, 0, 0)
    assert post(client, payload, 200) == result(0, 0, 0)
    [device] = all_rows(engine, DeviceRecord)
    assert device["device_id"] == payload["device_id"]
    assert device["app_version"] == "1.0"
    assert len(all_rows(engine, WorkspaceDeviceRecord)) == 1
    assert all_rows(engine, SyncBatchRecord) == []


def test_scoped_bulk_deletions_use_workspace_device_and_kind(pg_client) -> None:
    client, engine = pg_client
    response = client.post("/api/hosted/workspaces", json={"label": "synthetic"})
    assert response.status_code == 200
    hosted_auth = {"Authorization": f"Bearer {response.json()['ingest_token']}"}
    original = payload_for(1)
    original["workouts"][0]["id"] = original["metrics"][0]["id"]
    other_device = dict(original, device_id="device-2", export_id=str(UUID(int=2)))
    for upload, headers in [(original, HEADERS), (other_device, HEADERS), (original, hosted_auth)]:
        assert post(client, upload, 200, headers) == result(2, 0, 0)
    deletion = dict(original, export_id=str(UUID(int=3)), metrics=[], workouts=[], deletions=[
        {"id": original["metrics"][0]["id"], "kind": "metric"},
    ])
    assert post(client, deletion, 200) == result(0, 0, 1)
    assert post(client, deletion, 200) == result(0, 0, 0)
    assert len(all_rows(engine, HealthMetricRecord)) == 2
    assert len(all_rows(engine, HealthWorkoutRecord)) == 3


def test_concurrent_first_upload_and_replay_keep_exact_counts(pg_client) -> None:
    client, engine = pg_client
    payload = payload_for(1, per_kind=50)
    start = Barrier(2, timeout=5)

    def upload() -> dict:
        start.wait()
        return post(client, payload, 200)

    with ThreadPoolExecutor(max_workers=2) as executor:
        futures = [executor.submit(upload) for _ in range(2)]
        responses = [future.result(timeout=15) for future in futures]
    assert sorted(response["duplicates"] for response in responses) == [0, 100]
    assert all(response["received"] == 100 and response["deleted"] == 0 for response in responses)
    assert len(all_rows(engine, HealthMetricRecord)) == 50
    assert len(all_rows(engine, HealthWorkoutRecord)) == 50
    assert len(all_rows(engine, SyncBatchRecord)) == 1


def test_ingest_chunks_at_request_limit(pg_client) -> None:
    client, engine = pg_client
    payload = payload_for(1, per_kind=5000)
    assert post(client, payload, 200) == result(10000, 0, 0)
    assert post(client, payload, 200) == result(10000, 10000, 0)
    assert len(all_rows(engine, HealthMetricRecord)) == 5000
    assert len(all_rows(engine, HealthWorkoutRecord)) == 5000


def result(received: int, duplicates: int, deleted: int) -> dict:
    return {"ok": True, "received": received, "duplicates": duplicates, "deleted": deleted}


def ingest_state(engine: Engine) -> dict:
    models = (
        WorkspaceRecord, DeviceRecord, WorkspaceDeviceRecord, SyncBatchRecord,
        HealthMetricRecord, HealthWorkoutRecord,
    )
    return {model.__tablename__: all_rows(engine, model) for model in models}


@pytest.mark.skipif(not environ.get("HEALTHSYNC_INGEST_BENCHMARK"), reason="opt-in benchmark")
def test_ingest_benchmark(pg_client, monkeypatch) -> None:
    """Run with HEALTHSYNC_INGEST_BENCHMARK=1 and pytest -s on each revision."""
    client, engine = pg_client
    clock = count()

    class BenchmarkClock(datetime):
        @classmethod
        def now(cls, tz=None):
            return datetime(2026, 1, 1, tzinfo=timezone.utc) + timedelta(seconds=next(clock))

    monkeypatch.setattr(repository, "datetime", BenchmarkClock)
    for number in range(1, 6):
        upload = payload_for(number, per_kind=50)
        post(client, upload, 200)
        post(client, upload, 200)
    batches = [payload_for(number, per_kind=50) for number in range(6, 56)]
    print(f"Repository: {Path(repository.__file__).resolve()}")
    benchmark_requests(engine, client, batches, "new", result(100, 0, 0))
    benchmark_requests(engine, client, batches, "replay", result(100, 100, 0))


def benchmark_requests(engine, client, batches, phase, expected) -> None:
    timings = []
    statements = 0
    counts = []

    def before_execute(*_args) -> None:
        nonlocal statements
        statements += 1

    event.listen(engine, "before_cursor_execute", before_execute)
    try:
        for payload in batches:
            statements = 0
            start = perf_counter()
            assert post(client, payload, 200) == expected
            timings.append((perf_counter() - start) * 1000)
            counts.append(statements)
    finally:
        event.remove(engine, "before_cursor_execute", before_execute)
    state = json.dumps(ingest_state(engine), sort_keys=True, default=str)
    print(
        f"{phase}: n={len(timings)} SQL calls={sorted(set(counts))} "
        f"p50={median(timings):.2f} ms p95={quantiles(timings, n=100)[94]:.2f} ms "
        f"response={expected} state_sha256={sha256(state.encode()).hexdigest()}"
    )
