#!/usr/bin/env python3
"""Measure how much storage a slimmer hosted schema saves (MEG-152 Phase 1).

D1 is SQLite with 4 KB pages, so the bytes a row and its indexes take on a shard are the bytes
SQLite's `dbstat` reports for the same data in a local file. This script never connects to
Cloudflare. It works on a local copy only:

- `--synthetic N` builds a copy with about N metric rows, using the app's real ID, timestamp and
  type formats and the shipped migrations `cloudflare/migrations/0001`-`0007`.
- `--copy PATH` uses an existing SQLite file in the current schema, such as a `wrangler d1 export`
  of a restored copy loaded with `sqlite3`. The file is opened read-only.

It then copies every row, in its original insertion order, into each slim variant of
`scripts/d1-schema-size/slim.sql` and prints bytes per row for each table and index, as Markdown
and as JSON.

    python3 scripts/d1_schema_size.py --synthetic 1000000 --out /tmp/d1-size
"""

from __future__ import annotations

import argparse
import json
import random
import re
import shutil
import sqlite3
import sys
import uuid
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MIGRATIONS = ROOT / "cloudflare" / "migrations"
SLIM_SQL = Path(__file__).resolve().parent / "d1-schema-size" / "slim.sql"
PAGE_SIZE = 4096
BATCH_RECORDS_MAX = 100
ROWS_MAX = 50_000_000

# Each variant names the optional indexes in slim.sql that it keeps.
# "ties" keeps the device and record ID at the end of the time indexes, as today's indexes do,
# so rows that share a timestamp page in the same order without reading the table.
VARIANTS = {
    "slim_same_indexes": {"workspace_start", "batch", "ties"},
    "slim_no_batch_index": {"workspace_start", "ties"},
    "slim_minimal_indexes": set(),
}

# (type, unit, weight, metadata). Weights follow an Apple Watch wearer's mix of samples.
METRIC_TYPES = [
    ("heart_rate", "count/min", 30, {"HKMetadataKeyHeartRateMotionContext": "0"}),
    ("active_energy", "kcal", 22, {}),
    ("basal_energy", "kcal", 12, {}),
    ("step_count", "count", 10, {}),
    ("distance_walking_running", "m", 9, {}),
    ("apple_stand_time", "min", 3, {}),
    ("apple_exercise_time", "min", 3, {}),
    ("environmental_audio_exposure", "dBASPL", 3, {}),
    ("sleep_analysis", "min", 3,
     {"category_label": "core", "category_value": "3", "sleep_stage": "core"}),
    ("flights_climbed", "count", 2, {}),
    ("respiratory_rate", "count/min", 1, {}),
    ("hrv_sdnn", "ms", 1, {}),
    ("oxygen_saturation", "%", 1, {}),
]
WORKOUT_METADATA = {
    "average_heart_rate_bpm": "128.4", "max_heart_rate_bpm": "171", "average_mets": "7.9",
    "hk_workout_activity_type": "37", "HKIndoorWorkout": "0", "HKTimeZone": "Asia/Kolkata",
}


def stamp(micros: int) -> str:
    """Formats microseconds since the epoch exactly as the Worker stores timestamps."""
    moment = datetime.fromtimestamp(micros // 1_000_000, tz=timezone.utc)
    return moment.strftime("%Y-%m-%dT%H:%M:%S") + f".{micros % 1_000_000:06d}Z"


STAMP = re.compile(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})\.(\d{6})Z$")


def micros(text: str) -> int:
    match = STAMP.match(text)
    assert match is not None, "Stored timestamps are UTC with six fraction digits"
    whole = datetime.strptime(match.group(1), "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc)
    return int(whole.timestamp()) * 1_000_000 + int(match.group(2))


UUID_TEXT = re.compile(r"^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$")


def canonical_uuid(text: str) -> bytes | None:
    """Only the app's upper-case UUID text maps to 16 bytes, so the mapping is reversible."""
    if UUID_TEXT.match(text) is None:
        return None
    value = uuid.UUID(text)
    assert str(value).upper() == text, "Upper-case UUID text round-trips"
    return value.bytes


def compact_record_id(text: str) -> bytes | str:
    """`healthkit:<UUID>` becomes 16 bytes; any other record ID keeps its text."""
    if text.startswith("healthkit:"):
        packed = canonical_uuid(text[len("healthkit:"):])
        if packed is not None:
            return packed
    return text


def compact_export_id(text: str) -> bytes | str:
    packed = canonical_uuid(text)
    return text if packed is None else packed


def apply_migrations(db: sqlite3.Connection) -> None:
    paths = sorted(MIGRATIONS.glob("*.sql"))
    assert [path.name[:4] for path in paths] == ["0001", "0002", "0003", "0004", "0005",
                                                 "0006", "0007"], "Migrations are 0001-0007"
    for path in paths:
        db.executescript(path.read_text())


def open_new(path: Path) -> sqlite3.Connection:
    assert not path.exists(), "A measurement never overwrites a file"
    db = sqlite3.connect(path, isolation_level=None)
    db.execute(f"PRAGMA page_size={PAGE_SIZE}")
    db.execute("PRAGMA foreign_keys=ON")
    db.execute("PRAGMA journal_mode=OFF")
    db.execute("PRAGMA synchronous=OFF")
    return db


class Synthetic:
    """Generates workspaces whose uploads interleave in time, as on a live shard."""

    def __init__(self, metric_rows: int, seed: int, pad: int = 0) -> None:
        assert 0 < metric_rows <= ROWS_MAX, "The synthetic size is bounded"
        assert 0 <= pad <= 65_536, "Metadata padding is bounded"
        self.pad = pad
        self.rng = random.Random(seed)
        self.metric_rows = metric_rows
        self.now = micros("2026-12-15T00:00:00.000000Z")
        self.type_weights = [entry[2] for entry in METRIC_TYPES]

    def uid(self) -> str:
        return str(uuid.UUID(int=self.rng.getrandbits(128), version=4)).upper()

    def token(self, prefix: str) -> str:
        alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
        return prefix + "_" + "".join(self.rng.choice(alphabet) for _ in range(43))

    def workspaces(self) -> list[dict]:
        result, rows = [], 0
        while rows < self.metric_rows:
            per_day = self.rng.randint(300, 1500)
            history_days = self.rng.choice([30, 90, 180, 365, 730, 1095])
            total = min(per_day * history_days, self.metric_rows - rows)
            devices = [self.uid() for _ in range(2 if self.rng.random() < 0.3 else 1)]
            joined = self.now - self.rng.randint(1, 60) * 86_400_000_000
            result.append({"id": self.token("wk"), "devices": devices, "rows": total,
                           "per_day": per_day, "joined": joined})
            rows += total
        return result

    def batches(self, workspace: dict) -> list[dict]:
        """Backfill at signup in 100-record batches, then incremental syncs until now."""
        days_live = (self.now - workspace["joined"]) // 86_400_000_000
        live_rows = min(workspace["rows"] // 3, days_live * workspace["per_day"])
        backfill_rows = workspace["rows"] - live_rows
        span = backfill_rows / workspace["per_day"] * 86_400_000_000
        result, at = [], workspace["joined"]
        for start in range(0, backfill_rows, BATCH_RECORDS_MAX):
            count = min(BATCH_RECORDS_MAX, backfill_rows - start)
            first = workspace["joined"] - span + span * start / max(backfill_rows, 1)
            at += self.rng.randint(200_000, 900_000)
            result.append(self.batch(workspace, at, int(first), count))
        interval = max(1, (self.now - workspace["joined"]) // max(live_rows // 40, 1))
        for start in range(0, live_rows, 40):
            count = min(40, live_rows - start)
            at = workspace["joined"] + interval * (start // 40 + 1)
            result.append(self.batch(workspace, at, at - interval, count))
        return result

    def batch(self, workspace: dict, received: int, first: int, count: int) -> dict:
        device = self.rng.choice(workspace["devices"])
        width = max(count * 86_400_000_000 // workspace["per_day"], 1)
        return {"workspace": workspace["id"], "device": device, "received": received,
                "first": first, "width": width, "count": count, "seed": self.rng.getrandbits(64),
                "pad": self.pad}


def metric_rows(batch: dict, export_id: str) -> list[tuple]:
    rng = random.Random(batch["seed"])
    weights = [entry[2] for entry in METRIC_TYPES]
    rows = []
    for _ in range(batch["count"]):
        kind, unit, _, metadata = rng.choices(METRIC_TYPES, weights)[0]
        start = batch["first"] + rng.randrange(batch["width"])
        end = start if kind == "heart_rate" else start + rng.randint(1, 600) * 1_000_000
        record_id = "healthkit:" + str(uuid.UUID(int=rng.getrandbits(128), version=4)).upper()
        if rng.random() < 0.01:
            record_id = f"healthkit:aggregate:{kind}:{stamp(start)[:10]}"
            metadata = {"aggregation": "daily_sum", "aggregation_period": "day"}
        if batch["pad"] > 0:
            metadata = {**metadata, "HKMetadataKeySyncIdentifier": "x" * batch["pad"]}
        watch = rng.random() < 0.7
        source = "Alex’s Apple Watch" if watch else "Alex’s iPhone"
        bundle = "com.apple.health." + ("0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0" if watch
                                         else "1A2B3C4D-5E6F-7081-92A3-B4C5D6E7F809")
        rows.append((batch["workspace"], batch["device"], record_id, kind,
                     round(rng.uniform(0.1, 180.0), 3), unit, stamp(start), stamp(end),
                     source, bundle, json.dumps(metadata, separators=(",", ":")), export_id))
    return rows


def workout_row(batch: dict, export_id: str) -> tuple:
    rng = random.Random(batch["seed"] ^ 0x5EED)
    start = batch["first"] + rng.randrange(batch["width"])
    seconds = rng.randint(900, 5400)
    record_id = "healthkit:" + str(uuid.UUID(int=rng.getrandbits(128), version=4)).upper()
    metadata = json.dumps(WORKOUT_METADATA, separators=(",", ":"))
    return (batch["workspace"], batch["device"], record_id, "running", stamp(start),
            stamp(start + seconds * 1_000_000), float(seconds), 420.5, 360.2, 5012.7,
            "Alex’s Apple Watch", "com.apple.health.0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0",
            metadata, export_id)


def insert_workspaces(db: sqlite3.Connection, gen: Synthetic, workspaces: list[dict]) -> None:
    db.execute("BEGIN")
    for workspace in workspaces:
        joined = stamp(workspace["joined"])
        db.execute("INSERT INTO workspaces VALUES (?,?,NULL)", (workspace["id"], joined))
        for device in workspace["devices"]:
            db.execute("INSERT OR IGNORE INTO devices VALUES (?,?,?,?)",
                       (device, joined, stamp(gen.now), "1.0.4"))
            db.execute("INSERT INTO workspace_devices VALUES (?,?,?,?,NULL)",
                       (workspace["id"], device, joined, stamp(gen.now)))
        for kind in ("ingest", "agent_read"):
            token_hash = "%064x" % gen.rng.getrandbits(256)
            db.execute("INSERT INTO access_tokens VALUES (?,?,?,?,?,?,NULL)",
                       (gen.token("tok"), workspace["id"], kind, token_hash, joined,
                        stamp(gen.now)))
    db.execute("COMMIT")


METRIC_INSERT = "INSERT OR IGNORE INTO health_metrics VALUES (" + ",".join("?" * 12) + ")"
WORKOUT_INSERT = "INSERT INTO health_workouts VALUES (" + ",".join("?" * 14) + ")"


def insert_batch(db: sqlite3.Connection, gen: Synthetic, batch: dict) -> None:
    export_id = gen.uid()
    metrics = metric_rows(batch, export_id)
    workouts = [workout_row(batch, export_id)] if gen.rng.random() < 0.02 else []
    db.execute("BEGIN")
    db.execute("INSERT INTO sync_batches VALUES (?,?,?,?,?,2,'Asia/Kolkata','healthkit',?,?,?,?)",
               (batch["workspace"], export_id, batch["device"], stamp(batch["received"] - 5),
                stamp(batch["received"]), stamp(batch["first"]),
                stamp(batch["first"] + batch["width"]), len(metrics), len(workouts)))
    db.executemany(METRIC_INSERT, metrics)
    db.executemany(WORKOUT_INSERT, workouts)
    if gen.rng.random() < 0.05:
        db.execute("INSERT INTO ingest_deletions VALUES (?,?,'metric',?,1,?,NULL)",
                   (batch["workspace"], batch["device"], "healthkit:" + gen.uid(),
                    stamp(batch["received"] - 5)))
    db.execute("COMMIT")


def build_synthetic(path: Path, rows: int, seed: int, pad: int) -> None:
    db = open_new(path)
    apply_migrations(db)
    gen = Synthetic(rows, seed, pad)
    workspaces = gen.workspaces()
    insert_workspaces(db, gen, workspaces)
    batches = [batch for workspace in workspaces for batch in gen.batches(workspace)]
    batches.sort(key=lambda batch: batch["received"])
    for batch in batches:
        insert_batch(db, gen, batch)
    db.close()


class Slim:
    """Copies a current-schema database into one slim variant, keeping insertion order."""

    def __init__(self, source: sqlite3.Connection, target: sqlite3.Connection) -> None:
        self.source, self.target = source, target
        self.cache: dict[tuple, int] = {}

    def key(self, table: str, column: str, value: object) -> int:
        """Returns the integer for a value in a lookup table, inserting it the first time."""
        found = self.cache.get((table, column, value))
        if found is None:
            cursor = self.target.execute(f"SELECT rowid FROM {table} WHERE {column}=?", (value,))
            row = cursor.fetchone()
            assert row is not None, "Every referenced value was copied first"
            found = row[0]
            self.cache[(table, column, value)] = found
        return found

    def word(self, value: str) -> int:
        found = self.cache.get(("strings", value))
        if found is None:
            self.target.execute("INSERT OR IGNORE INTO strings(value) VALUES (?)", (value,))
            found = self.target.execute("SELECT sid FROM strings WHERE value=?",
                                        (value,)).fetchone()[0]
            self.cache[("strings", value)] = found
        return found

    def source_key(self, name: str, bundle: str | None) -> int:
        found = self.cache.get(("sources", name, bundle))
        if found is None:
            cursor = self.target.execute(
                "INSERT INTO sources(name,bundle_id) VALUES (?,?) RETURNING src", (name, bundle))
            found = cursor.fetchone()[0]
            self.cache[("sources", name, bundle)] = found
        return found

    def rows(self, sql: str):
        cursor = self.source.execute(sql)
        while True:
            chunk = cursor.fetchmany(10_000)
            if not chunk:
                return
            yield chunk

    def copy_identities(self) -> None:
        for chunk in self.rows("SELECT id,created_at,label FROM workspaces ORDER BY rowid"):
            self.target.executemany("INSERT INTO workspaces(id,created_at,label) VALUES (?,?,?)",
                                    [(row[0], micros(row[1]), row[2]) for row in chunk])
        for chunk in self.rows("SELECT * FROM devices ORDER BY rowid"):
            self.target.executemany(
                "INSERT INTO devices(device_id,first_seen_at,last_seen_at,app_version) "
                "VALUES (?,?,?,?)", [(r[0], micros(r[1]), micros(r[2]), r[3]) for r in chunk])
        for chunk in self.rows("SELECT * FROM workspace_devices ORDER BY rowid"):
            self.target.executemany("INSERT INTO workspace_devices VALUES (?,?,?,?,?)", [
                (self.key("workspaces", "id", r[0]), self.key("devices", "device_id", r[1]),
                 micros(r[2]), micros(r[3]), r[4]) for r in chunk])
        for chunk in self.rows("SELECT * FROM access_tokens ORDER BY rowid"):
            self.target.executemany("INSERT INTO access_tokens VALUES (?,?,?,?,?,?,?)", [
                (r[0], self.key("workspaces", "id", r[1]), 0 if r[2] == "ingest" else 1,
                 bytes.fromhex(r[3]), micros(r[4]), r[5] and micros(r[5]),
                 r[6] and micros(r[6])) for r in chunk])

    def copy_batches(self) -> None:
        sql = ("SELECT workspace_id,export_id,device_id,generated_at,received_at,schema_version,"
               "timezone,source,date_range_start,date_range_end,metrics_count,workouts_count "
               "FROM sync_batches ORDER BY rowid")
        for chunk in self.rows(sql):
            for r in chunk:
                wk = self.key("workspaces", "id", r[0])
                cursor = self.target.execute(
                    "INSERT INTO sync_batches VALUES (NULL,?,?,?,?,?,?,?,?,?,?,?,?) "
                    "RETURNING batch",
                    (wk, compact_export_id(r[1]), self.key("devices", "device_id", r[2]),
                     micros(r[3]), micros(r[4]), r[5], self.word(r[6]), self.word(r[7]),
                     micros(r[8]), micros(r[9]), r[10], r[11]))
                self.cache[("batch", r[0], r[1])] = cursor.fetchone()[0]

    def shared(self, r: tuple) -> tuple:
        """Workspace, device and record ID: the first three columns of both health tables."""
        return (self.key("workspaces", "id", r[0]), self.key("devices", "device_id", r[1]),
                compact_record_id(r[2]))

    def copy_metrics(self) -> None:
        sql = ("SELECT workspace_id,device_id,id,type,value,unit,start_at,end_at,source_name,"
               "source_bundle_id,metadata,export_id FROM health_metrics ORDER BY rowid")
        for chunk in self.rows(sql):
            self.target.executemany(
                "INSERT INTO health_metrics VALUES (NULL,?,?,?,?,?,?,?,?,?,?,?)", [
                    (*self.shared(r), self.word(r[3]), r[4], self.word(r[5]), micros(r[6]),
                     micros(r[7]) - micros(r[6]), self.source_key(r[8], r[9]),
                     None if r[10] == "{}" else r[10], self.cache[("batch", r[0], r[11])])
                    for r in chunk])

    def copy_workouts(self) -> None:
        sql = ("SELECT workspace_id,device_id,id,activity_type,start_at,end_at,duration_seconds,"
               "total_energy_kcal,active_energy_kcal,distance_meters,source_name,"
               "source_bundle_id,metadata,export_id FROM health_workouts ORDER BY rowid")
        for chunk in self.rows(sql):
            self.target.executemany(
                "INSERT INTO health_workouts VALUES (NULL,?,?,?,?,?,?,?,?,?,?,?,?,?)", [
                    (*self.shared(r), self.word(r[3]), micros(r[4]),
                     micros(r[5]) - micros(r[4]), r[6], r[7], r[8], r[9],
                     self.source_key(r[10], r[11]), None if r[12] == "{}" else r[12],
                     self.cache[("batch", r[0], r[13])]) for r in chunk])

    def copy_deletions(self) -> None:
        sql = "SELECT * FROM ingest_deletions ORDER BY rowid"
        for chunk in self.rows(sql):
            self.target.executemany("INSERT INTO ingest_deletions VALUES (?,?,?,?,?,?,?)", [
                (self.key("workspaces", "id", r[0]), self.key("devices", "device_id", r[1]),
                 0 if r[2] == "metric" else 1, compact_record_id(r[3]), r[4], micros(r[5]),
                 r[6] and self.cache[("batch", r[0], r[6])]) for r in chunk])


def slim_schema(keep: set[str]) -> str:
    """Keeps a statement unless its "-- index:NAME" tag names an index the variant drops."""
    kept = []
    for statement in SLIM_SQL.read_text().split(";"):
        tag = re.search(r"^-- index:(\w+)$", statement, re.MULTILINE)
        if tag is None or tag.group(1) in keep:
            kept.append(statement.replace("/*ties*/", ", dev, rid" if "ties" in keep else ""))
    return ";".join(kept)


def convert(source_path: Path, target_path: Path, keep: set[str]) -> None:
    source = sqlite3.connect(f"file:{source_path}?mode=ro", uri=True)
    target = open_new(target_path)
    target.executescript(slim_schema(keep))
    slim = Slim(source, target)
    target.execute("BEGIN")
    for step in (slim.copy_identities, slim.copy_batches, slim.copy_metrics,
                 slim.copy_workouts, slim.copy_deletions):
        step()
    target.execute("COMMIT")
    for table in ("workspaces", "devices", "workspace_devices", "access_tokens", "sync_batches",
                  "health_metrics", "health_workouts", "ingest_deletions"):
        count = f"SELECT count(*) FROM {table}"
        assert source.execute(count).fetchone() == target.execute(count).fetchone(), \
            "The slim copy holds every row"
    target.close()
    source.close()


def measure(path: Path) -> dict:
    """Bytes on disk for each table and index, from SQLite's own page accounting."""
    db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    owners = dict(db.execute("SELECT name,tbl_name FROM sqlite_master WHERE type IN "
                             "('table','index')").fetchall())
    objects = {}
    for name, pages, payload in db.execute(
            "SELECT name,count(*),sum(payload) FROM dbstat GROUP BY name ORDER BY name"):
        objects[name] = {"table": owners.get(name, name), "bytes": pages * PAGE_SIZE,
                         "payload": payload}
    counts = {table: db.execute(f"SELECT count(*) FROM {table}").fetchone()[0]
              for table in ("health_metrics", "health_workouts", "sync_batches",
                            "ingest_deletions", "workspaces")}
    page_count = db.execute("PRAGMA page_count").fetchone()[0]
    free = db.execute("PRAGMA freelist_count").fetchone()[0]
    db.close()
    return {"file_bytes": page_count * PAGE_SIZE, "free_bytes": free * PAGE_SIZE,
            "rows": counts, "objects": objects}


def compacted_bytes(path: Path) -> int:
    """The file size after VACUUM on a scratch copy, which repacks every B-tree page full.

    `VACUUM INTO` is not used: in SQLite 3.45 it keeps half-empty index pages as they are.
    """
    target = path.with_suffix(".vacuum.sqlite")
    assert not target.exists(), "A measurement never overwrites a file"
    shutil.copyfile(path, target)
    db = sqlite3.connect(target, isolation_level=None)
    db.execute("VACUUM")
    db.close()
    size = target.stat().st_size
    target.unlink()
    return size


def health_rows(result: dict) -> int:
    return result["rows"]["health_metrics"] + result["rows"]["health_workouts"]


def summary_lines(results: dict) -> list[str]:
    base = results["current"]
    lines = ["| Schema | File | Per health row | Saving | After VACUUM | Saving |",
             "| --- | ---: | ---: | ---: | ---: | ---: |"]
    for name, result in results.items():
        rows = health_rows(result)
        lines.append(
            f"| {name} | {result['file_bytes'] / 1e6:,.1f} MB "
            f"| {result['file_bytes'] / rows:,.0f} B "
            f"| {base['file_bytes'] / result['file_bytes']:.2f}x "
            f"| {result['compacted_bytes'] / rows:,.0f} B "
            f"| {base['compacted_bytes'] / result['compacted_bytes']:.2f}x |")
    return lines


def breakdown_lines(name: str, result: dict) -> list[str]:
    rows = health_rows(result)
    lines = [f"\n**{name}**, bytes per health row (metrics and workouts together):\n",
             "| Object | Table | Bytes per row | Share |", "| --- | --- | ---: | ---: |"]
    ordered = sorted(result["objects"].items(), key=lambda item: -item[1]["bytes"])
    for object_name, entry in ordered:
        if entry["bytes"] / result["file_bytes"] < 0.001:
            continue
        lines.append(f"| {object_name} | {entry['table']} | {entry['bytes'] / rows:,.0f} "
                     f"| {100 * entry['bytes'] / result['file_bytes']:.1f}% |")
    return lines


def report(results: dict, source: str) -> str:
    rows = results["current"]["rows"]
    lines = [f"Source: {source}. Rows: {rows['health_metrics']:,} metrics, "
             f"{rows['health_workouts']:,} workouts, {rows['sync_batches']:,} batches, "
             f"{rows['ingest_deletions']:,} tombstones, {rows['workspaces']:,} workspaces.\n"]
    lines += summary_lines(results)
    for name in ("current", "slim_no_batch_index"):
        lines += breakdown_lines(name, results[name])
    return "\n".join(lines) + "\n"


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--synthetic", type=int, metavar="METRIC_ROWS")
    source.add_argument("--copy", type=Path, metavar="SQLITE_FILE")
    parser.add_argument("--out", type=Path, required=True, help="A new, empty directory.")
    parser.add_argument("--seed", type=int, default=152)
    parser.add_argument("--metadata-pad", type=int, default=0, metavar="BYTES",
                        help="Add this many bytes of metadata to every synthetic metric.")
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    args.out.mkdir(mode=0o700, parents=True, exist_ok=False)
    current = args.out / "current.sqlite"
    if args.synthetic is not None:
        build_synthetic(current, args.synthetic, args.seed, args.metadata_pad)
        source = f"synthetic copy, seed {args.seed}, metadata padding {args.metadata_pad} B"
    else:
        current = args.copy.resolve()
        source = "copy of a current-schema database"
    results = {"current": measure(current)}
    for name, keep in VARIANTS.items():
        path = args.out / f"{name}.sqlite"
        convert(current, path, keep)
        results[name] = measure(path)
    for name, result in results.items():
        path = current if name == "current" else args.out / f"{name}.sqlite"
        result["compacted_bytes"] = compacted_bytes(path)
    (args.out / "results.json").write_text(json.dumps(results, indent=2) + "\n")
    text = report(results, source)
    (args.out / "results.md").write_text(text)
    print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
