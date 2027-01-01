"""Run against a disposable cluster only. No CloudBase credentials or user data."""
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import time
import tempfile
from uuid import uuid4

import pytest

from test_api import sample
from backend.schemas import AgentHealthDataResponse

pytestmark = pytest.mark.skipif(
    os.getenv("TEST_CLOUDBASE_POSTGRES") != "1", reason="requires initdb and pg_ctl"
)


@pytest.fixture
def database():
    with tempfile.TemporaryDirectory(dir="/tmp") as root:
        yield from cluster(Path(root))


def cluster(tmp_path):
    import psycopg

    data = tmp_path / "pg"
    subprocess.run(["initdb", "-D", data, "-U", "postgres", "-A", "trust",
                    "--locale=C", "-E", "UTF8"], check=True)
    control = ["pg_ctl", "-D", data]
    subprocess.run([*control, "-l", tmp_path / "postgres.log", "-o",
                    f"-k '{tmp_path}' -h ''", "start"], check=True)
    try:
        def connect():
            return psycopg.connect(host=str(tmp_path), user="postgres", autocommit=True)

        with connect() as conn:
            conn.execute("CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role")
            migrations = Path(__file__).resolve().parents[2] / "cloudbase/migrations"
            for path in sorted(migrations.glob("*.sql")):
                conn.execute(path.read_text())
            conn.execute("SET ROLE service_role")
            yield conn, connect
    finally:
        subprocess.run([*control, "stop", "-m", "fast"], check=True)


def ingest(conn, batch):
    body = json.dumps(batch, sort_keys=True)
    return conn.execute("SELECT healthbridge_ingest(%s::jsonb,%s)",
                        (body, sha256(body.encode()).hexdigest())).fetchone()[0]


def digest(conn, offset=0):
    query = "SELECT healthbridge_digest(NULL,NULL,NULL,500,%s)"
    return conn.execute(query, (offset,)).fetchone()[0]


def test_corrections_replay_and_scoped_delete(database):
    import psycopg

    conn, _ = database
    batch = sample()
    metric = batch["metrics"][0]
    metric.update(id="healthkit:aggregate:steps:2026-10-18", type="steps", value=1000,
                  unit="count", metadata={"aggregation": "daily_sum"})
    workout = dict(id="run", activity_type="walk", duration_seconds=60, source_name="Watch",
                   start_at=metric["start_at"], end_at=metric["end_at"], metadata={},
                   distance_meters=None, active_energy_kcal=None, total_energy_kcal=None,
                   source_bundle_id=None)
    batch["workouts"] = [workout]
    assert ingest(conn, batch)["duplicates"] == 0
    changed = dict(batch, export_id=str(uuid4()), timezone="UTC",
                   metrics=[dict(metric, value=5000,
                                 metadata={"aggregation": "daily_sum", "v": 2})],
                   workouts=[dict(workout, activity_type="run", duration_seconds=120,
                                  end_at="2026-10-18T01:02:00Z", metadata={"corrected": True})])
    ack = dict(ok=True, received=2, duplicates=2, deleted=0)
    assert ingest(conn, changed) == ingest(conn, changed) == ingest(conn, batch) == ack
    with pytest.raises(psycopg.errors.UniqueViolation):
        ingest(conn, dict(batch, metrics=[]))
    result = digest(conn)
    AgentHealthDataResponse.model_validate(dict(result, agent_schema_version=2,
                                                workspace_id="self_hosted", range={}))
    assert len(result["syncs"]) == 2
    assert result["metrics"][0]["metadata"]["v"] == 2
    assert result["metrics"][0]["timezone"] == "UTC"
    assert result["metrics"][0]["export_id"] == changed["export_id"]
    assert result["workouts"][0]["metadata"]["corrected"]
    assert result["workout_daily_summaries"][0]["duration_minutes"] == 2
    assert result["catalog"]["activity_types"] == ["run"]
    ingest(conn, dict(batch, device_id="other"))
    raw = dict(metric, id="raw", metadata={}, value=7)
    ingest(conn, dict(batch, export_id=str(uuid4()), metrics=[raw], workouts=[]))
    assert digest(conn)["metric_daily_summaries"][0]["total_value"] == 6000
    deletion = dict(batch, export_id=str(uuid4()), metrics=[], workouts=[],
                    deletions=[dict(kind="metric", id=metric["id"]),
                               dict(kind="workout", id="run")])
    assert ingest(conn, deletion)["deleted"] == 2
    assert ingest(conn, deletion)["deleted"] == 0
    assert ingest(conn, dict(batch, export_id=str(uuid4())))["duplicates"] == 2
    result = digest(conn)
    assert [w["device_id"] for w in result["workouts"]] == ["other"]
    assert result["metric_daily_summaries"][0]["total_value"] == 1007


def test_digest_snapshot_during_write(database):
    conn, connect = database
    batch = sample()
    item = dict(batch["metrics"][0], value=1)
    batch["metrics"] = [dict(item, id=f"sample-{i:04}") for i in range(501)]
    ingest(conn, batch)
    first, last = digest(conn), digest(conn, 500)
    assert first["page"]["has_more"] and not last["page"]["has_more"]
    rows = first["metrics"] + last["metrics"]
    assert [m["id"] for m in rows] == [m["id"] for m in batch["metrics"]]
    assert first["metric_daily_summaries"] == last["metric_daily_summaries"]

    # Hold a statement after snapshot acquisition until a second connection commits.
    with connect() as reader, ThreadPoolExecutor(1) as pool:
        conn.execute("SELECT pg_advisory_lock(42)")
        try:
            pending = pool.submit(reader.execute, """
                WITH gate AS MATERIALIZED (SELECT pg_advisory_xact_lock(42))
                SELECT healthbridge_digest(NULL,NULL,NULL,500,0) FROM gate
            """)
            for _ in range(500):
                if conn.execute("SELECT 1 FROM pg_locks WHERE pid=%s AND NOT granted",
                                (reader.info.backend_pid,)).fetchone():
                    break
                time.sleep(.01)
            else:
                pytest.fail("snapshot barrier was not reached")
            new_item = dict(item, id="a", value=10)
            ingest(conn, dict(batch, export_id=str(uuid4()), metrics=[new_item]))
        finally:
            conn.execute("SELECT pg_advisory_unlock(42)")
        during = pending.result().fetchone()[0]
    assert during == first
    assert during["metric_daily_summaries"][0]["total_value"] == 501
    after = digest(conn)
    assert after["metrics"][0]["id"] == "a"
    assert after["metric_daily_summaries"][0]["total_value"] == 511
    assert after["metric_daily_summaries"][0]["sample_count"] == 502
