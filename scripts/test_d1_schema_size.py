"""Tests for the MEG-152 schema size measurement.

Goal: the slim copy holds the same rows with reversible keys, and the measurement runs end to end
on a small synthetic copy without touching anything outside its output directory.
"""

from __future__ import annotations

from pathlib import Path
import sqlite3
import subprocess
import sys
import uuid

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import d1_schema_size as size  # noqa: E402


def test_timestamps_round_trip() -> None:
    for text in ("2026-12-15T00:00:00.000000Z", "1970-01-01T00:00:00.000001Z",
                 "2026-02-28T23:59:59.999999Z"):
        assert size.stamp(size.micros(text)) == text


def test_only_app_uuids_are_packed() -> None:
    value = str(uuid.uuid4()).upper()
    assert size.compact_record_id("healthkit:" + value) == uuid.UUID(value).bytes
    assert size.compact_record_id("healthkit:" + value.lower()) == "healthkit:" + value.lower()
    assert size.compact_record_id(value) == value
    aggregate = "healthkit:aggregate:step_count:2026-12-01"
    assert size.compact_record_id(aggregate) == aggregate
    assert size.compact_export_id(value) == uuid.UUID(value).bytes
    assert size.compact_export_id("retry-7") == "retry-7"


def test_variants_drop_only_their_indexes() -> None:
    names = {}
    for variant, keep in size.VARIANTS.items():
        db = sqlite3.connect(":memory:")
        db.executescript(size.slim_schema(keep))
        names[variant] = {row[0] for row in db.execute(
            "SELECT name FROM sqlite_master WHERE type='index' AND name LIKE 'metrics_%'")}
    assert names["slim_same_indexes"] == {"metrics_key", "metrics_workspace_type_start",
                                          "metrics_workspace_start", "metrics_batch"}
    assert names["slim_no_batch_index"] == names["slim_same_indexes"] - {"metrics_batch"}
    assert names["slim_minimal_indexes"] == {"metrics_key", "metrics_workspace_type_start"}


def dbstat_available() -> bool:
    try:
        sqlite3.connect(":memory:").execute("SELECT count(*) FROM dbstat")
    except sqlite3.OperationalError:
        return False
    return True


@pytest.mark.skipif(not dbstat_available(), reason="This SQLite build has no dbstat table")
def test_measurement_runs_end_to_end(tmp_path: Path) -> None:
    out = tmp_path / "run"
    script = Path(size.__file__)
    result = subprocess.run([sys.executable, str(script), "--synthetic", "3000", "--out",
                             str(out)], capture_output=True, text=True, check=True)
    assert "| current |" in result.stdout
    assert (out / "results.json").exists()
    for variant in size.VARIANTS:
        current = size.measure(out / "current.sqlite")
        slim = size.measure(out / f"{variant}.sqlite")
        assert slim["rows"] == current["rows"]
        assert slim["file_bytes"] < current["file_bytes"]
