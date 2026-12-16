"""API tests for the self-hosted and hosted HealthSync backend.

Goal: every endpoint keeps its wire contract (status codes, JSON shapes, error messages), uploads
stay idempotent, workspaces never see each other's data, and agent summaries count each sample
once.

Method: each test builds the real FastAPI app over a fresh SQLite file with foreign keys turned
on, drives it through FastAPI's TestClient, and checks responses and, where it matters, rows.
"""

from __future__ import annotations

from copy import deepcopy
from pathlib import Path
from threading import Event

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import event
from sqlalchemy.exc import OperationalError

from backend.app import create_app
from backend.config import Settings
from backend.database import create_engine_for_url, create_session_factory
from backend.models import Base
from backend.schemas import SYNC_PAYLOAD_RECORDS_MAX


SYNC_PATH = "/api/apple-health/sync"


def sync_status(client: TestClient, headers: dict, payload: dict) -> int:
    return client.post(SYNC_PATH, headers=headers, json=payload).status_code


def make_client(tmp_path: Path, hosted: bool = False) -> TestClient:
    database_url = f"sqlite+pysqlite:///{tmp_path / 'healthsync.sqlite'}"
    engine = create_engine_for_url(database_url)
    # Enforce foreign keys like Postgres does; SQLite skips them by default.
    event.listen(
        engine,
        "connect",
        lambda connection, _: connection.execute("PRAGMA foreign_keys=ON"),
    )
    Base.metadata.create_all(engine)
    session_factory = create_session_factory(engine)
    app = create_app(
        Settings(
            database_url=database_url,
            api_token="test-token",
            token_hash_secret="test-hash-secret",
            hosted_public_base_url="https://healthsync.example.test",
            hosted_provisioning_enabled=hosted,
        ),
        session_factory=session_factory,
    )
    app.state.session_factory = session_factory
    return TestClient(app)


def sample_payload(export_id: str = "11111111-1111-4111-8111-111111111111") -> dict:
    return {
        "device_id": "device-1",
        "export_id": export_id,
        "generated_at": "2026-05-31T10:00:00.000Z",
        "timezone": "Asia/Kolkata",
        "source": "ios-healthkit",
        "schema_version": 1,
        "date_range": {
            "start": "2026-05-30T10:00:00.000Z",
            "end": "2026-05-31T10:00:00.000Z",
        },
        "metrics": [
            {
                "id": "healthkit:metric-1",
                "type": "stepCount",
                "value": 1200,
                "unit": "count",
                "start_at": "2026-05-31T09:00:00.000Z",
                "end_at": "2026-05-31T10:00:00.000Z",
                "source_name": "iPhone",
                "source_bundle_id": "com.apple.Health",
                "metadata": {"HKWasUserEntered": "false"},
            }
        ],
        "workouts": [
            {
                "id": "healthkit:workout-1",
                "activity_type": "running",
                "start_at": "2026-05-31T08:00:00.000Z",
                "end_at": "2026-05-31T08:30:00.000Z",
                "duration_seconds": 1800,
                "total_energy_kcal": 250,
                "active_energy_kcal": 230,
                "distance_meters": 5000,
                "source_name": "Apple Watch",
                "source_bundle_id": "com.apple.Health",
                "metadata": {"weather": "clear"},
            }
        ],
    }


def test_readiness_reports_database_failure_and_recovery(tmp_path: Path) -> None:
    client = make_client(tmp_path)
    engine = client.app.state.session_factory.kw["bind"]

    def fail_database(*_args: object) -> None:
        raise OperationalError(None, None, RuntimeError("internal database detail"))

    ready = client.get("/ready")
    assert ready.status_code == 200
    assert ready.json() == {"ok": True}

    event.listen(engine, "before_cursor_execute", fail_database)
    try:
        unavailable = client.get("/ready")
        assert unavailable.status_code == 503
        assert unavailable.json() == {"ok": False}
        health = client.get("/health")
        assert health.status_code == 200
        assert health.json() == {"ok": True}
    finally:
        event.remove(engine, "before_cursor_execute", fail_database)

    recovered = client.get("/ready")
    assert recovered.status_code == 200
    assert recovered.json() == {"ok": True}


def test_readiness_deadline_includes_pool_checkout(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr("backend.app.READINESS_TIMEOUT_SECONDS", 0.2)
    with make_client(tmp_path) as client:
        engine = client.app.state.session_factory.kw["bind"]
        release_checkout = Event()
        checkouts = []

        def stall_checkout(*_args: object) -> None:
            checkouts.append(1)
            if not release_checkout.wait(timeout=5):
                raise AssertionError("The checkout outlasted the readiness response.")

        event.listen(engine, "checkout", stall_checkout)
        try:
            for _ in range(2):
                response = client.get("/ready")
                assert response.status_code == 503
                assert response.json() == {"ok": False}
            assert checkouts == [1], "A second probe must not join a stalled checkout."
            assert client.get("/health").status_code == 200
        finally:
            release_checkout.set()


def test_sync_requires_bearer_token(tmp_path: Path) -> None:
    client = make_client(tmp_path)
    response = client.post("/api/apple-health/sync", json=sample_payload())
    assert response.status_code == 401


def test_sync_rejects_wrong_token(tmp_path: Path) -> None:
    client = make_client(tmp_path)
    response = client.post(
        "/api/apple-health/sync",
        headers={"Authorization": "Bearer wrong-token"},
        json=sample_payload(),
    )
    assert response.status_code == 403


def test_sync_persists_and_dedupes_records(tmp_path: Path) -> None:
    client = make_client(tmp_path)
    headers = {"Authorization": "Bearer test-token", "X-App-Version": "1.0"}

    first = client.post("/api/apple-health/sync", headers=headers, json=sample_payload())
    assert first.status_code == 200
    assert first.json() == {"ok": True, "received": 2, "duplicates": 0, "deleted": 0}

    second = client.post("/api/apple-health/sync", headers=headers, json=sample_payload())
    assert second.status_code == 200
    assert second.json() == {"ok": True, "received": 2, "duplicates": 2, "deleted": 0}


def test_sync_upserts_newest_values_for_existing_record_ids(tmp_path: Path) -> None:
    client = make_client(tmp_path)
    headers = {"Authorization": "Bearer test-token"}
    assert sync_status(client, headers, sample_payload()) == 200

    updated = sample_payload("22222222-2222-4222-8222-222222222222")
    updated["metrics"][0]["value"] = 9876
    updated["metrics"][0]["metadata"] = {"corrected": True}
    response = client.post("/api/apple-health/sync", headers=headers, json=updated)

    assert response.status_code == 200
    assert response.json() == {"ok": True, "received": 2, "duplicates": 2, "deleted": 0}
    metrics_path = "/api/apple-health/metrics?device_id=device-1"
    metrics = client.get(metrics_path, headers=headers).json()["items"]
    assert len(metrics) == 1
    assert metrics[0]["value"] == 9876
    assert metrics[0]["metadata"] == {"corrected": True}


def test_empty_sync_is_accepted_without_persisting_empty_batch(tmp_path: Path) -> None:
    client = make_client(tmp_path, hosted=True)
    provisioned = client.post("/api/hosted/workspaces", json={"label": "Personal Health"}).json()
    payload = sample_payload()
    payload["metrics"] = []
    payload["workouts"] = []

    response = client.post(
        "/api/apple-health/sync",
        headers={"Authorization": f"Bearer {provisioned['ingest_token']}", "X-App-Version": "1.0"},
        json=payload,
    )

    assert response.status_code == 200
    assert response.json() == {"ok": True, "received": 0, "duplicates": 0, "deleted": 0}
    with client.app.state.session_factory() as db:
        from backend.models import SyncBatchRecord

        assert db.query(SyncBatchRecord).count() == 0


def test_sync_deletions_are_device_scoped_and_idempotent(tmp_path: Path) -> None:
    client = make_client(tmp_path)
    headers = {"Authorization": "Bearer test-token"}
    assert sync_status(client, headers, sample_payload()) == 200

    wrong_device_deletion = sample_payload("22222222-2222-4222-8222-222222222222")
    wrong_device_deletion["device_id"] = "device-2"
    wrong_device_deletion["metrics"] = []
    wrong_device_deletion["workouts"] = []
    wrong_device_deletion["deletions"] = [
        {"id": "healthkit:metric-1", "kind": "metric"},
        {"id": "healthkit:workout-1", "kind": "workout"},
    ]
    wrong_device = client.post(SYNC_PATH, headers=headers, json=wrong_device_deletion)
    assert wrong_device.status_code == 200
    assert wrong_device.json()["deleted"] == 0

    deletion = deepcopy(wrong_device_deletion)
    deletion["device_id"] = "device-1"
    deletion["export_id"] = "33333333-3333-4333-8333-333333333333"
    first = client.post("/api/apple-health/sync", headers=headers, json=deletion)
    second = client.post("/api/apple-health/sync", headers=headers, json=deletion)

    assert first.status_code == 200
    assert first.json() == {"ok": True, "received": 0, "duplicates": 0, "deleted": 2}
    assert second.status_code == 200
    assert second.json() == {"ok": True, "received": 0, "duplicates": 0, "deleted": 0}
    metrics_path = "/api/apple-health/metrics?device_id=device-1"
    workouts_path = "/api/apple-health/workouts?device_id=device-1"
    assert client.get(metrics_path, headers=headers).json()["items"] == []
    assert client.get(workouts_path, headers=headers).json()["items"] == []


def test_sync_rejects_more_records_than_one_request_may_hold(tmp_path: Path) -> None:
    client = make_client(tmp_path)
    headers = {"Authorization": "Bearer test-token"}
    deletions = [
        {"id": f"healthkit:metric-{index}", "kind": "metric"}
        for index in range(SYNC_PAYLOAD_RECORDS_MAX)
    ]
    payload = sample_payload()
    payload["deletions"] = deletions

    # One list at the limit plus the sample's two records is over the total.
    response = client.post(SYNC_PATH, headers=headers, json=payload)
    assert response.status_code == 413
    assert response.json() == {"detail": "Too many records"}

    # One list past its own limit fails validation before the total is checked.
    payload["metrics"] = []
    payload["workouts"] = []
    payload["deletions"] = deletions + [{"id": "healthkit:extra", "kind": "metric"}]
    assert sync_status(client, headers, payload) == 422

    # Nothing from the refused requests was stored.
    metrics_path = "/api/apple-health/metrics?device_id=device-1"
    assert client.get(metrics_path, headers=headers).json()["items"] == []


def test_fetch_metrics_workouts_and_syncs(tmp_path: Path) -> None:
    client = make_client(tmp_path)
    headers = {"Authorization": "Bearer test-token"}
    client.post("/api/apple-health/sync", headers=headers, json=sample_payload())

    metrics_path = "/api/apple-health/metrics?device_id=device-1&type=stepCount"
    metrics = client.get(metrics_path, headers=headers)
    assert metrics.status_code == 200
    assert metrics.json()["items"][0]["id"] == "healthkit:metric-1"
    assert metrics.json()["items"][0]["metadata"] == {"HKWasUserEntered": "false"}

    workouts = client.get("/api/apple-health/workouts?device_id=device-1", headers=headers)
    assert workouts.status_code == 200
    assert workouts.json()["items"][0]["id"] == "healthkit:workout-1"
    assert workouts.json()["items"][0]["metadata"] == {"weather": "clear"}

    syncs = client.get("/api/apple-health/syncs?device_id=device-1", headers=headers)
    assert syncs.status_code == 200
    assert syncs.json()["items"][0]["export_id"] == "11111111-1111-4111-8111-111111111111"


def test_fetch_endpoints_require_token(tmp_path: Path) -> None:
    client = make_client(tmp_path)
    assert client.get("/api/apple-health/metrics").status_code == 401
    assert client.get("/api/apple-health/workouts").status_code == 401
    assert client.get("/api/apple-health/syncs").status_code == 401


def test_hosted_provisioning_returns_tokens_and_stores_hashes(tmp_path: Path) -> None:
    client = make_client(tmp_path, hosted=True)

    response = client.post("/api/hosted/workspaces", json={"label": "Personal Health"})

    assert response.status_code == 200
    body = response.json()
    assert body["workspace_id"].startswith("wk_")
    assert body["backend_url"] == "https://healthsync.example.test"
    assert body["ingest_token"].startswith("hs_ingest_")
    assert body["agent_token"].startswith("hs_agent_")
    assert body["agent_endpoint"] == "https://healthsync.example.test/api/agent/health-data"

    with client.app.state.session_factory() as db:
        from backend.models import AccessTokenRecord

        tokens = db.query(AccessTokenRecord).all()
        assert len(tokens) == 2
        assert {token.kind for token in tokens} == {"ingest", "agent_read"}
        assert all(not token.token_hash.startswith("hs_") for token in tokens)
        assert all(body["ingest_token"] != token.token_hash for token in tokens)
        assert all(body["agent_token"] != token.token_hash for token in tokens)


def test_hosted_provisioning_can_be_disabled(tmp_path: Path) -> None:
    client = make_client(tmp_path, hosted=False)

    response = client.post("/api/hosted/workspaces", json={"label": "Personal Health"})

    assert response.status_code == 404


def test_hosted_sync_rows_are_workspace_scoped(tmp_path: Path) -> None:
    client = make_client(tmp_path, hosted=True)
    provisioned = client.post("/api/hosted/workspaces", json={"label": "Personal Health"}).json()
    headers = {"Authorization": f"Bearer {provisioned['ingest_token']}", "X-App-Version": "1.0"}

    response = client.post("/api/apple-health/sync", headers=headers, json=sample_payload())

    assert response.status_code == 200
    with client.app.state.session_factory() as db:
        from backend.models import HealthMetricRecord, HealthWorkoutRecord, SyncBatchRecord

        batch = db.query(SyncBatchRecord).one()
        metric = db.query(HealthMetricRecord).one()
        workout = db.query(HealthWorkoutRecord).one()
        assert batch.workspace_id == provisioned["workspace_id"]
        assert metric.workspace_id == provisioned["workspace_id"]
        assert workout.workspace_id == provisioned["workspace_id"]


def test_hosted_deletions_cannot_cross_workspace_boundaries(tmp_path: Path) -> None:
    client = make_client(tmp_path, hosted=True)
    first = client.post("/api/hosted/workspaces", json={"label": "First"}).json()
    second = client.post("/api/hosted/workspaces", json={"label": "Second"}).json()
    first_ingest = {"Authorization": f"Bearer {first['ingest_token']}"}
    second_ingest = {"Authorization": f"Bearer {second['ingest_token']}"}
    first_agent = {"Authorization": f"Bearer {first['agent_token']}"}
    second_agent = {"Authorization": f"Bearer {second['agent_token']}"}

    assert sync_status(client, first_ingest, sample_payload()) == 200
    assert sync_status(client, second_ingest, sample_payload()) == 200

    deletion = sample_payload("22222222-2222-4222-8222-222222222222")
    deletion["metrics"] = []
    deletion["workouts"] = []
    deletion["deletions"] = [
        {"id": "healthkit:metric-1", "kind": "metric"},
        {"id": "healthkit:workout-1", "kind": "workout"},
    ]
    response = client.post("/api/apple-health/sync", headers=first_ingest, json=deletion)

    assert response.status_code == 200
    assert response.json()["deleted"] == 2
    assert client.get("/api/agent/health-data", headers=first_agent).json()["metrics"] == []
    assert client.get("/api/agent/health-data", headers=first_agent).json()["workouts"] == []
    assert len(client.get("/api/agent/health-data", headers=second_agent).json()["metrics"]) == 1
    assert len(client.get("/api/agent/health-data", headers=second_agent).json()["workouts"]) == 1


def test_hosted_token_capabilities_are_separated(tmp_path: Path) -> None:
    client = make_client(tmp_path, hosted=True)
    provisioned = client.post("/api/hosted/workspaces", json={"label": "Personal Health"}).json()
    ingest_headers = {"Authorization": f"Bearer {provisioned['ingest_token']}"}
    agent_headers = {"Authorization": f"Bearer {provisioned['agent_token']}"}

    upload = client.post("/api/apple-health/sync", headers=ingest_headers, json=sample_payload())
    assert upload.status_code == 200

    ingest_read = client.get("/api/agent/metrics", headers=ingest_headers)
    assert ingest_read.status_code == 403

    agent_upload = client.post(
        "/api/apple-health/sync",
        headers=agent_headers,
        json=sample_payload("22222222-2222-4222-8222-222222222222"),
    )
    assert agent_upload.status_code == 403

    agent_read = client.get("/api/agent/metrics", headers=agent_headers)
    assert agent_read.status_code == 200
    assert agent_read.json()["workspace_id"] == provisioned["workspace_id"]

    empty_read = client.get("/api/agent/metrics?type=noSuchType", headers=agent_headers).json()
    assert empty_read["items"] == []
    assert empty_read["workspace_id"] == provisioned["workspace_id"]
    for path in ("/api/agent/workouts", "/api/agent/syncs"):
        response = client.get(path, headers=agent_headers)
        assert response.json()["workspace_id"] == provisioned["workspace_id"]


def test_hosted_agent_token_can_be_rotated_with_ingest_token(tmp_path: Path) -> None:
    client = make_client(tmp_path, hosted=True)
    provisioned = client.post("/api/hosted/workspaces", json={"label": "Personal Health"}).json()
    ingest_headers = {"Authorization": f"Bearer {provisioned['ingest_token']}"}
    old_agent_headers = {"Authorization": f"Bearer {provisioned['agent_token']}"}
    client.post("/api/apple-health/sync", headers=ingest_headers, json=sample_payload())

    response = client.post("/api/hosted/agent-token", headers=ingest_headers)

    assert response.status_code == 200
    rotated = response.json()
    assert rotated["workspace_id"] == provisioned["workspace_id"]
    assert rotated["agent_endpoint"] == "https://healthsync.example.test/api/agent/health-data"
    assert rotated["agent_token"].startswith("hs_agent_")
    assert rotated["agent_token"] != provisioned["agent_token"]

    old_read = client.get("/api/agent/health-data", headers=old_agent_headers)
    assert old_read.status_code == 403

    new_read = client.get(
        "/api/agent/health-data",
        headers={"Authorization": f"Bearer {rotated['agent_token']}"},
    )
    assert new_read.status_code == 200
    assert new_read.json()["workspace_id"] == provisioned["workspace_id"]
    assert len(new_read.json()["metrics"]) == 1

    next_rotation = client.post("/api/hosted/agent-token", headers=ingest_headers)
    assert next_rotation.status_code == 200
    expectations = (
        (rotated["agent_token"], 403),
        (next_rotation.json()["agent_token"], 200),
    )
    for token, expected_status in expectations:
        read = client.get("/api/agent/health-data", headers={"Authorization": f"Bearer {token}"})
        assert read.status_code == expected_status


def test_hosted_agent_token_rotation_rejects_agent_token(tmp_path: Path) -> None:
    client = make_client(tmp_path, hosted=True)
    provisioned = client.post("/api/hosted/workspaces", json={"label": "Personal Health"}).json()

    response = client.post(
        "/api/hosted/agent-token",
        headers={"Authorization": f"Bearer {provisioned['agent_token']}"},
    )

    assert response.status_code == 403


def test_hosted_workspace_reset_deletes_current_workspace_and_returns_new_host(
    tmp_path: Path,
) -> None:
    client = make_client(tmp_path, hosted=True)
    provisioned = client.post("/api/hosted/workspaces", json={"label": "Personal Health"}).json()
    other = client.post("/api/hosted/workspaces", json={"label": "Other Device"}).json()
    ingest_headers = {"Authorization": f"Bearer {provisioned['ingest_token']}"}
    old_agent_headers = {"Authorization": f"Bearer {provisioned['agent_token']}"}

    client.post("/api/apple-health/sync", headers=ingest_headers, json=sample_payload())
    client.post(
        "/api/apple-health/sync",
        headers={"Authorization": f"Bearer {other['ingest_token']}"},
        json=sample_payload("22222222-2222-4222-8222-222222222222"),
    )

    response = client.post(
        "/api/hosted/workspaces/reset",
        headers=ingest_headers,
        json={"label": "Personal Health"},
    )

    assert response.status_code == 200
    reset = response.json()
    assert reset["workspace_id"].startswith("wk_")
    assert reset["workspace_id"] != provisioned["workspace_id"]
    assert reset["backend_url"] == "https://healthsync.example.test"
    assert reset["ingest_token"].startswith("hs_ingest_")
    assert reset["agent_token"].startswith("hs_agent_")
    assert reset["agent_endpoint"] == "https://healthsync.example.test/api/agent/health-data"

    assert client.get("/api/agent/health-data", headers=old_agent_headers).status_code == 403
    assert sync_status(client, ingest_headers, sample_payload()) == 403
    assert client.post("/api/hosted/agent-token", headers=ingest_headers).status_code == 403
    second_reset = client.post("/api/hosted/workspaces/reset", headers=ingest_headers, json={})
    assert second_reset.status_code == 403

    new_read = client.get(
        "/api/agent/health-data",
        headers={"Authorization": f"Bearer {reset['agent_token']}"},
    )
    assert new_read.status_code == 200
    assert new_read.json()["workspace_id"] == reset["workspace_id"]
    assert new_read.json()["metrics"] == []
    assert new_read.json()["workouts"] == []
    assert new_read.json()["syncs"] == []
    new_upload = client.post(
        "/api/apple-health/sync",
        headers={"Authorization": f"Bearer {reset['ingest_token']}"},
        json=sample_payload(),
    )
    assert new_upload.status_code == 200

    other_read = client.get(
        "/api/agent/health-data",
        headers={"Authorization": f"Bearer {other['agent_token']}"},
    )
    assert other_read.status_code == 200
    assert other_read.json()["workspace_id"] == other["workspace_id"]
    other_export_ids = [item["export_id"] for item in other_read.json()["syncs"]]
    assert other_export_ids == ["22222222-2222-4222-8222-222222222222"]


def test_agent_endpoint_returns_only_own_workspace_data(tmp_path: Path) -> None:
    client = make_client(tmp_path, hosted=True)
    first = client.post("/api/hosted/workspaces", json={"label": "First"}).json()
    second = client.post("/api/hosted/workspaces", json={"label": "Second"}).json()

    first_ingest_headers = {"Authorization": f"Bearer {first['ingest_token']}"}
    client.post(SYNC_PATH, headers=first_ingest_headers, json=sample_payload())
    client.post(
        "/api/apple-health/sync",
        headers={"Authorization": f"Bearer {second['ingest_token']}"},
        json=sample_payload("22222222-2222-4222-8222-222222222222"),
    )

    first_agent_headers = {"Authorization": f"Bearer {first['agent_token']}"}
    response = client.get("/api/agent/health-data", headers=first_agent_headers)

    assert response.status_code == 200
    body = response.json()
    assert body["workspace_id"] == first["workspace_id"]
    assert [item["export_id"] for item in body["syncs"]] == ["11111111-1111-4111-8111-111111111111"]


def test_agent_health_data_filters_metrics_by_type(tmp_path: Path) -> None:
    client = make_client(tmp_path, hosted=True)
    provisioned = client.post("/api/hosted/workspaces", json={"label": "Personal Health"}).json()
    headers = {"Authorization": f"Bearer {provisioned['ingest_token']}"}

    step_payload = sample_payload()
    heart_rate_payload = deepcopy(sample_payload("22222222-2222-4222-8222-222222222222"))
    heart_rate_payload["device_id"] = "device-2"
    heart_rate_payload["metrics"][0]["id"] = "healthkit:metric-2"
    heart_rate_payload["metrics"][0]["type"] = "heartRate"

    client.post("/api/apple-health/sync", headers=headers, json=step_payload)
    client.post("/api/apple-health/sync", headers=headers, json=heart_rate_payload)

    response = client.get(
        "/api/agent/health-data?type=heartRate",
        headers={"Authorization": f"Bearer {provisioned['agent_token']}"},
    )

    assert response.status_code == 200
    assert [item["type"] for item in response.json()["metrics"]] == ["heartRate"]


def test_agent_health_data_filters_syncs_by_requested_range(tmp_path: Path) -> None:
    client = make_client(tmp_path, hosted=True)
    provisioned = client.post("/api/hosted/workspaces", json={"label": "Personal Health"}).json()
    headers = {"Authorization": f"Bearer {provisioned['ingest_token']}"}

    in_range_payload = sample_payload()
    out_of_range_payload = deepcopy(sample_payload("22222222-2222-4222-8222-222222222222"))
    out_of_range_payload["generated_at"] = "2026-04-15T10:00:00.000Z"
    out_of_range_payload["date_range"] = {
        "start": "2026-04-14T10:00:00.000Z",
        "end": "2026-04-15T10:00:00.000Z",
    }

    client.post("/api/apple-health/sync", headers=headers, json=in_range_payload)
    client.post("/api/apple-health/sync", headers=headers, json=out_of_range_payload)

    response = client.get(
        "/api/agent/health-data?from=2026-05-01T00:00:00.000Z&to=2026-05-31T23:59:59.000Z",
        headers={"Authorization": f"Bearer {provisioned['agent_token']}"},
    )

    assert response.status_code == 200
    export_ids = [item["export_id"] for item in response.json()["syncs"]]
    assert export_ids == ["11111111-1111-4111-8111-111111111111"]


def test_agent_health_data_returns_digest_schema_for_agents(tmp_path: Path) -> None:
    client = make_client(tmp_path, hosted=True)
    provisioned = client.post("/api/hosted/workspaces", json={"label": "Personal Health"}).json()
    headers = {"Authorization": f"Bearer {provisioned['ingest_token']}"}

    payload = sample_payload()
    payload["metrics"][0]["metadata"] = {
        "HKWasUserEntered": False,
        "sample_count": 1,
    }
    client.post("/api/apple-health/sync", headers=headers, json=payload)

    response = client.get(
        "/api/agent/health-data",
        headers={"Authorization": f"Bearer {provisioned['agent_token']}"},
    )

    assert response.status_code == 200
    body = response.json()
    assert body["agent_schema_version"] == 2
    assert body["page"] == {"limit": 100, "offset": 0, "has_more": False}
    assert body["catalog"] == {
        "metric_types": ["stepCount"],
        "activity_types": ["running"],
        "timezones": ["Asia/Kolkata"],
        "devices": [{"device_id": "device-1", "label": None}],
    }
    assert body["metrics"][0]["local_date"] == "2026-05-31"
    assert body["metrics"][0]["timezone"] == "Asia/Kolkata"
    assert body["metrics"][0]["metadata"] == {
        "HKWasUserEntered": False,
        "sample_count": 1,
    }
    assert body["metric_daily_summaries"] == [
        {
            "local_date": "2026-05-31",
            "type": "stepCount",
            "unit": "count",
            "sample_count": 1,
            "total_value": 1200.0,
            "average_value": 1200.0,
            "minimum_value": 1200.0,
            "maximum_value": 1200.0,
        }
    ]
    assert body["workout_daily_summaries"] == [
        {
            "local_date": "2026-05-31",
            "activity_type": "running",
            "workout_count": 1,
            "duration_minutes": 30.0,
            "distance_km": 5.0,
            "total_energy_kcal": 250.0,
            "active_energy_kcal": 230.0,
        }
    ]


def test_agent_health_data_reports_has_more_when_result_is_limited(tmp_path: Path) -> None:
    client = make_client(tmp_path, hosted=True)
    provisioned = client.post("/api/hosted/workspaces", json={"label": "Personal Health"}).json()
    headers = {"Authorization": f"Bearer {provisioned['ingest_token']}"}

    first_payload = sample_payload()
    second_payload = deepcopy(sample_payload("22222222-2222-4222-8222-222222222222"))
    second_payload["device_id"] = "device-2"
    second_payload["metrics"][0]["id"] = "healthkit:metric-2"

    client.post("/api/apple-health/sync", headers=headers, json=first_payload)
    client.post("/api/apple-health/sync", headers=headers, json=second_payload)

    response = client.get(
        "/api/agent/health-data?limit=1",
        headers={"Authorization": f"Bearer {provisioned['agent_token']}"},
    )

    assert response.status_code == 200
    assert response.json()["page"] == {"limit": 1, "offset": 0, "has_more": True}


def test_agent_daily_summary_uses_all_matching_samples_not_only_current_page(
    tmp_path: Path,
) -> None:
    client = make_client(tmp_path, hosted=True)
    provisioned = client.post("/api/hosted/workspaces", json={"label": "Personal Health"}).json()
    ingest_headers = {"Authorization": f"Bearer {provisioned['ingest_token']}"}

    payload = sample_payload()
    payload["workouts"] = [
        {
            **payload["workouts"][0],
            "id": f"healthkit:workout-{index}",
            "start_at": f"2026-05-31T0{index}:10:00.000Z",
            "end_at": f"2026-05-31T0{index}:40:00.000Z",
        }
        for index in range(1, 4)
    ]
    payload["metrics"] = [
        {
            **payload["metrics"][0],
            "id": f"healthkit:metric-{index}",
            "value": value,
            "start_at": f"2026-05-31T0{index}:00:00.000Z",
            "end_at": f"2026-05-31T0{index}:05:00.000Z",
        }
        for index, value in enumerate((10, 20, 30), start=1)
    ]
    client.post("/api/apple-health/sync", headers=ingest_headers, json=payload)

    response = client.get(
        "/api/agent/health-data?type=stepCount&limit=2",
        headers={"Authorization": f"Bearer {provisioned['agent_token']}"},
    )

    assert response.status_code == 200
    body = response.json()
    assert len(body["metrics"]) == 2
    assert body["page"]["has_more"] is True
    assert body["metric_daily_summaries"] == [
        {
            "local_date": "2026-05-31",
            "type": "stepCount",
            "unit": "count",
            "sample_count": 3,
            "total_value": 60.0,
            "average_value": 20.0,
            "minimum_value": 10.0,
            "maximum_value": 30.0,
        }
    ]
    assert body["workout_daily_summaries"] == [
        {
            "local_date": "2026-05-31",
            "activity_type": "running",
            "workout_count": 3,
            "duration_minutes": 90.0,
            "distance_km": 15.0,
            "total_energy_kcal": 750.0,
            "active_energy_kcal": 690.0,
        }
    ]


def test_agent_daily_summary_prefers_daily_aggregate_over_overlapping_raw_samples(
    tmp_path: Path,
) -> None:
    client = make_client(tmp_path, hosted=True)
    provisioned = client.post("/api/hosted/workspaces", json={"label": "Personal Health"}).json()
    ingest_headers = {"Authorization": f"Bearer {provisioned['ingest_token']}"}

    payload = sample_payload()
    raw_template = {
        **payload["metrics"][0],
        "type": "dietary_protein",
        "unit": "g",
        "source_name": "MyFitnessPal",
        "source_bundle_id": "com.myfitnesspal.mfp",
        "metadata": {},
    }
    payload["metrics"] = [
        {
            **raw_template,
            "id": "healthkit:11111111-1111-4111-8111-111111111111",
            "value": 20,
            "start_at": "2026-05-31T08:00:00.000Z",
            "end_at": "2026-05-31T08:05:00.000Z",
            "metadata": {"aggregation": "daily_sum", "aggregation_period": "day"},
        },
        {
            **raw_template,
            "id": "healthkit:22222222-2222-4222-8222-222222222222",
            "value": 30,
            "start_at": "2026-05-31T12:00:00.000Z",
            "end_at": "2026-05-31T12:05:00.000Z",
        },
        {
            **raw_template,
            "id": "healthkit:aggregate:dietary_protein:2026-05-31",
            "value": 50,
            "start_at": "2026-05-30T18:30:00.000Z",
            "end_at": "2026-05-31T18:30:00.000Z",
            "source_name": "Apple Health",
            "source_bundle_id": None,
            "metadata": {"aggregation": "daily_sum", "aggregation_period": "day"},
        },
    ]

    assert sync_status(client, ingest_headers, payload) == 200
    response = client.get(
        "/api/agent/health-data?type=dietary_protein",
        headers={"Authorization": f"Bearer {provisioned['agent_token']}"},
    )

    assert response.status_code == 200
    assert response.json()["metric_daily_summaries"] == [
        {
            "local_date": "2026-05-31",
            "type": "dietary_protein",
            "unit": "g",
            "sample_count": 1,
            "total_value": 50.0,
            "average_value": 50.0,
            "minimum_value": 50.0,
            "maximum_value": 50.0,
        }
    ]


def test_agent_daily_summary_preserves_raw_samples_from_devices_without_an_aggregate(
    tmp_path: Path,
) -> None:
    client = make_client(tmp_path, hosted=True)
    provisioned = client.post("/api/hosted/workspaces", json={"label": "Personal Health"}).json()
    ingest_headers = {"Authorization": f"Bearer {provisioned['ingest_token']}"}

    first_device = sample_payload()
    first_device["metrics"] = [
        {
            **first_device["metrics"][0],
            "id": "healthkit:aggregate:dietary_protein:2026-05-31",
            "type": "dietary_protein",
            "value": 50,
            "unit": "g",
            "start_at": "2026-05-30T18:30:00.000Z",
            "end_at": "2026-05-31T18:30:00.000Z",
            "metadata": {"aggregation": "daily_sum", "aggregation_period": "day"},
        }
    ]
    second_device = deepcopy(first_device)
    second_device["device_id"] = "device-2"
    second_device["export_id"] = "22222222-2222-4222-8222-222222222222"
    second_device["metrics"] = [
        {
            **second_device["metrics"][0],
            "id": "healthkit:33333333-3333-4333-8333-333333333333",
            "value": 10,
            "metadata": {"aggregation": "daily_average"},
        },
        {
            **second_device["metrics"][0],
            "value": 15,
            "metadata": {},
        },
    ]

    assert sync_status(client, ingest_headers, first_device) == 200
    assert sync_status(client, ingest_headers, second_device) == 200
    response = client.get(
        "/api/agent/health-data?type=dietary_protein",
        headers={"Authorization": f"Bearer {provisioned['agent_token']}"},
    )

    assert response.status_code == 200
    assert response.json()["metric_daily_summaries"] == [
        {
            "local_date": "2026-05-31",
            "type": "dietary_protein",
            "unit": "g",
            "sample_count": 3,
            "total_value": 75.0,
            "average_value": 25.0,
            "minimum_value": 10.0,
            "maximum_value": 50.0,
        }
    ]


def test_workout_mapping_upgrade_and_unknown_types_preserve_existing_records(
    tmp_path: Path,
) -> None:
    client = make_client(tmp_path)
    headers = {"Authorization": "Bearer test-token", "X-App-Version": "1.0"}
    legacy = sample_payload()
    legacy["workouts"][0]["activity_type"] = "other"
    assert sync_status(client, headers, legacy) == 200

    updated = deepcopy(legacy)
    updated["export_id"] = "22222222-2222-4222-8222-222222222222"
    updated["workouts"][0]["activity_type"] = "elliptical"
    updated["workouts"][0]["metadata"]["hk_workout_activity_type"] = "16"
    for _ in range(2):
        response = client.post("/api/apple-health/sync", headers=headers, json=updated)
        assert response.status_code == 200
        assert response.json()["duplicates"] == 2
    workouts = client.get("/api/apple-health/workouts", headers=headers).json()["items"]
    assert len(workouts) == 1
    assert workouts[0]["id"] == legacy["workouts"][0]["id"]
    assert workouts[0]["activity_type"] == "elliptical"
    assert workouts[0]["metadata"] == {"weather": "clear", "hk_workout_activity_type": "16"}

    updated["workouts"][0]["activity_type"] = "hk_9999"
    updated["workouts"][0]["metadata"]["hk_workout_activity_type"] = "9999"
    assert sync_status(client, headers, updated) == 200
    workouts = client.get("/api/apple-health/workouts", headers=headers).json()["items"]
    assert len(workouts) == 1
    assert workouts[0]["activity_type"] == "hk_9999"


def test_workout_summaries_round_trip_and_clear_unavailable_values_on_reread(
    tmp_path: Path,
) -> None:
    client = make_client(tmp_path)
    headers = {"Authorization": "Bearer test-token", "X-App-Version": "1.0.1"}
    payload = sample_payload()
    workout = payload["workouts"][0]
    workout.update(
        activity_type="rowing",
        active_energy_kcal=240,
        total_energy_kcal=275,
        distance_meters=3450,
    )
    workout["metadata"] = {
        "hk_workout_activity_type": "35",
        "average_heart_rate_bpm": "122.0",
        "max_heart_rate_bpm": "158.0",
        "average_mets": "4.5",
        "workout_effort_score": "7.0",
        "estimated_workout_effort_score": "6.0",
        "user_tag": "keep-me",
    }
    assert sync_status(client, headers, payload) == 200
    stored = client.get("/api/apple-health/workouts", headers=headers).json()["items"]
    assert len(stored) == 1
    compared_keys = [
        "activity_type",
        "active_energy_kcal",
        "total_energy_kcal",
        "distance_meters",
        "metadata",
    ]
    for key in compared_keys:
        assert stored[0][key] == workout[key]

    payload["export_id"] = "22222222-2222-4222-8222-222222222222"
    workout.pop("total_energy_kcal")
    workout["metadata"] = {"hk_workout_activity_type": "35", "user_tag": "keep-me"}
    assert sync_status(client, headers, payload) == 200
    stored = client.get("/api/apple-health/workouts", headers=headers).json()["items"]
    assert len(stored) == 1
    assert stored[0]["total_energy_kcal"] is None
    assert stored[0]["active_energy_kcal"] == 240
    assert stored[0]["metadata"] == workout["metadata"]


ROUTES_PATH = "/api/apple-health/routes"
ROUTE_POINTS_PER_PART_MAX = 2_000
ROUTE_POINTS_PER_EXPORT_MAX = 100_000


def route_points(count: int, second_offset: int = 0) -> list[dict]:
    return [
        {
            "t": f"2026-05-31T10:{(index + second_offset) // 60 % 60:02d}:"
            f"{(index + second_offset) % 60:02d}Z",
            "lat": 12.9,
            "lon": 77.6,
        }
        for index in range(count)
    ]


def route_part(export_id: str, part: int, parts: int, points: list[dict]) -> dict:
    return {
        "device_id": "device-1",
        "export_id": export_id,
        "route_id": "route-1",
        "workout_id": "healthkit:workout-1",
        "part": part,
        "parts": parts,
        "points": points,
    }


def test_route_parts_publish_once_complete_and_reject_replacements(tmp_path: Path) -> None:
    # Goal: a route appears only when every part arrived, and retries are duplicates, not edits.
    client = make_client(tmp_path)
    headers = {"Authorization": "Bearer test-token"}
    export_id = "33333333-3333-4333-8333-333333333333"
    first = route_part(export_id, 1, 2, route_points(3))
    second = route_part(export_id, 2, 2, route_points(3, second_offset=10))

    staged = client.post(ROUTES_PATH, headers=headers, json=first)
    assert staged.json() == {"ok": True, "completed": 0, "duplicates": 0, "deleted": 0}
    retried = client.post(ROUTES_PATH, headers=headers, json=first)
    assert retried.json() == {"ok": True, "completed": 0, "duplicates": 1, "deleted": 0}
    replaced = client.post(
        ROUTES_PATH,
        headers=headers,
        json=route_part(export_id, 1, 2, route_points(4)),
    )
    assert replaced.status_code == 409
    assert replaced.json()["detail"] == "A route part cannot be replaced within the same export"

    completed = client.post(ROUTES_PATH, headers=headers, json=second)
    assert completed.json() == {"ok": True, "completed": 1, "duplicates": 0, "deleted": 0}
    after_completion = client.post(ROUTES_PATH, headers=headers, json=second)
    assert after_completion.json()["duplicates"] == 1

    routes = client.get(
        "/api/apple-health/workouts/healthkit:workout-1/route",
        headers=headers,
    ).json()["items"]
    assert len(routes) == 1
    assert len(routes[0]["points"]) == 6


def test_route_deletions_are_idempotent_per_export(tmp_path: Path) -> None:
    # Goal: a deletion list applies once, and its export cannot later carry a different list.
    client = make_client(tmp_path)
    headers = {"Authorization": "Bearer test-token"}
    upload = route_part("44444444-4444-4444-8444-444444444444", 1, 1, route_points(2))
    assert client.post(ROUTES_PATH, headers=headers, json=upload).json()["completed"] == 1

    deletion = {
        "device_id": "device-1",
        "export_id": "55555555-5555-4555-8555-555555555555",
        "deleted_route_ids": ["route-1", "route-unknown"],
    }
    first = client.post(ROUTES_PATH, headers=headers, json=deletion)
    assert first.json() == {"ok": True, "completed": 0, "duplicates": 0, "deleted": 1}
    reordered = dict(deletion, deleted_route_ids=["route-unknown", "route-1"])
    retried = client.post(ROUTES_PATH, headers=headers, json=reordered)
    assert retried.json() == {"ok": True, "completed": 0, "duplicates": 1, "deleted": 0}
    changed = client.post(
        ROUTES_PATH,
        headers=headers,
        json=dict(deletion, deleted_route_ids=["route-1"]),
    )
    assert changed.status_code == 409


def test_route_point_limits_reject_oversized_parts_and_exports(tmp_path: Path) -> None:
    # Goal: both route limits hold exactly at their values: per request and per export.
    client = make_client(tmp_path)
    headers = {"Authorization": "Bearer test-token"}
    export_id = "66666666-6666-4666-8666-666666666666"
    oversized_part = route_part(export_id, 1, 1, route_points(ROUTE_POINTS_PER_PART_MAX + 1))
    assert client.post(ROUTES_PATH, headers=headers, json=oversized_part).status_code == 422

    parts_full = ROUTE_POINTS_PER_EXPORT_MAX // ROUTE_POINTS_PER_PART_MAX
    parts = parts_full + 1
    full_part_points = route_points(ROUTE_POINTS_PER_PART_MAX)
    for part in range(1, parts_full + 1):
        body = route_part(export_id, part, parts, full_part_points)
        assert client.post(ROUTES_PATH, headers=headers, json=body).status_code == 200

    one_too_many = route_part(export_id, parts, parts, route_points(1))
    response = client.post(ROUTES_PATH, headers=headers, json=one_too_many)
    assert response.status_code == 413
    assert response.json()["detail"] == "A route export cannot exceed 100000 points"
