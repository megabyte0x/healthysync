"""Offline, private portable snapshots for the seven HealthSync tables."""

# A snapshot is a JSON document {"tables": {table: [row, ...]}} holding every row of the seven
# tables that the hosted API shares with the self-hosted backend. Snapshots hold private health
# data, so every file this script writes is created with mode 0600, an output never overwrites an
# input, and errors never print input values or paths.
#
# The canonical form makes two snapshots of the same data byte-identical: rows are sorted by
# primary key, timestamps are UTC with microseconds, floats are finite with no negative zero, and
# JSON keys are sorted. A manifest stores only each table's row count and canonical SHA-256.

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import re
import sqlite3
import sys
import tempfile


PRIMARY_KEYS = {
    "workspaces": ("id",),
    "devices": ("device_id",),
    "workspace_devices": ("workspace_id", "device_id"),
    "access_tokens": ("id",),
    "sync_batches": ("workspace_id", "export_id"),
    "health_metrics": ("workspace_id", "device_id", "id"),
    "health_workouts": ("workspace_id", "device_id", "id"),
}
COLUMNS = {
    "workspaces": {"id", "created_at", "label"},
    "devices": {"device_id", "first_seen_at", "last_seen_at", "app_version"},
    "workspace_devices": {"workspace_id", "device_id", "created_at", "last_seen_at", "label"},
    "access_tokens": {
        "id", "workspace_id", "kind", "token_hash", "created_at", "last_used_at", "revoked_at",
    },
    "sync_batches": {
        "workspace_id", "export_id", "device_id", "generated_at", "received_at",
        "schema_version", "timezone", "source", "date_range_start", "date_range_end",
        "metrics_count", "workouts_count",
    },
    "health_metrics": {
        "workspace_id", "device_id", "id", "type", "value", "unit", "start_at",
        "end_at", "source_name", "source_bundle_id", "metadata", "export_id",
    },
    "health_workouts": {
        "workspace_id", "device_id", "id", "activity_type", "start_at", "end_at",
        "duration_seconds", "total_energy_kcal", "active_energy_kcal", "distance_meters",
        "source_name", "source_bundle_id", "metadata", "export_id",
    },
}
TIMESTAMPS = {
    "created_at", "first_seen_at", "last_seen_at", "last_used_at", "revoked_at",
    "generated_at", "received_at", "date_range_start", "date_range_end", "start_at", "end_at",
}
FLOATS = {
    "value", "duration_seconds", "total_energy_kcal", "active_energy_kcal", "distance_meters",
}
# Cloudflare D1 binds at most 100 parameters per statement, and import binds one row at a time.
STATEMENT_BINDS_MAX = 100
# A table with more rows than this could not be held in memory as JSON; reaching the bound is an
# operating error, not a reason to keep reading.
TABLE_ROWS_MAX = 100_000_000
# Fractions with one to five digits are padded to the six that `fromisoformat` accepts everywhere.
SHORT_FRACTION_PATTERN = re.compile(r"\.(\d{1,5})(?=(?:Z|[+-]\d{2}:\d{2})$)")
TIMESTAMP_FRACTION_DIGITS = 6
# The D1 tables that Cloudflare manages itself. Export skips them; import refuses them.
MANAGED_TABLES = {"_cf_METADATA", "d1_migrations"}
PRIVATE_FILE_MODE = 0o600

assert set(COLUMNS) == set(PRIMARY_KEYS)
for _table, _primary_key in PRIMARY_KEYS.items():
    assert set(_primary_key) <= COLUMNS[_table]
    assert len(COLUMNS[_table]) <= STATEMENT_BINDS_MAX
del _table, _primary_key


def canonical_json(value):
    # Every option that changes the bytes is explicit, because the manifest hashes these bytes.
    return json.dumps(
        value,
        sort_keys=True,
        ensure_ascii=False,
        separators=(",", ":"),
        allow_nan=False,
    )


def canonical_snapshot(data):
    # The snapshot is untrusted input, so every check raises ValueError rather than asserting.
    if not isinstance(data, dict):
        raise ValueError("Invalid snapshot structure")
    if set(data) != {"tables"}:
        raise ValueError("Invalid snapshot structure")
    tables = data["tables"]
    if not isinstance(tables, dict):
        raise ValueError("Snapshot must contain exactly the seven supported tables")
    if set(tables) != set(PRIMARY_KEYS):
        raise ValueError("Snapshot must contain exactly the seven supported tables")
    result = {}
    for table, primary_key in PRIMARY_KEYS.items():
        if not isinstance(tables[table], list):
            raise ValueError("Invalid snapshot table")
        result[table] = canonical_table_rows(table, primary_key, tables[table])
        assert len(result[table]) == len(tables[table])
    canonical = json.loads(canonical_json({"tables": result}))
    assert set(canonical["tables"]) == set(PRIMARY_KEYS)
    return canonical


def canonical_table_rows(table, primary_key, sources):
    """Return the table's rows in canonical form, sorted by primary key."""
    assert table in PRIMARY_KEYS
    assert isinstance(sources, list)
    if len(sources) > TABLE_ROWS_MAX:
        raise ValueError("Snapshot table has too many rows")
    rows = []
    seen = set()
    for source in sources:
        if not isinstance(source, dict):
            raise ValueError("Unsupported snapshot column")
        if not set(source) <= COLUMNS[table]:
            raise ValueError("Unsupported snapshot column")
        for key in primary_key:
            if not isinstance(source.get(key), str):
                raise ValueError("Missing or invalid primary key")
        key = tuple(source[key] for key in primary_key)
        if key in seen:
            raise ValueError("Duplicate snapshot primary key")
        seen.add(key)
        rows.append(canonical_row(source))
    assert len(seen) == len(rows)
    return sorted(rows, key=lambda row: tuple(row[key] for key in primary_key))


def canonical_row(source):
    row = {}
    for column, value in source.items():
        if column in TIMESTAMPS and value is not None:
            value = canonical_timestamp(value)
        elif column in FLOATS and value is not None:
            value = canonical_float(value)
        elif column != "metadata" and isinstance(value, (dict, list)):
            # Only the metadata column holds structured JSON; anything else would be ambiguous.
            raise ValueError("Unexpected structured value")
        row[column] = value
    assert set(row) == set(source)
    return row


def canonical_timestamp(value):
    """Return a timestamp as UTC with exactly six fractional digits and a Z suffix."""
    if not isinstance(value, str):
        raise ValueError("Invalid timestamp")
    normalized = SHORT_FRACTION_PATTERN.sub(
        lambda match: "." + match.group(1).ljust(TIMESTAMP_FRACTION_DIGITS, "0"),
        value,
    )
    parsed = datetime.fromisoformat(normalized.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        raise ValueError("Timestamp must include a timezone")
    if parsed.utcoffset() is None:
        raise ValueError("Timestamp must include a timezone")
    utc_text = parsed.astimezone(timezone.utc).isoformat(timespec="microseconds")
    canonical = utc_text.replace("+00:00", "Z")
    assert canonical.endswith("Z")
    return canonical


def canonical_float(value):
    """Return a finite float, with negative zero folded into zero."""
    # A bool is an int in Python, but true is not a measurement.
    if isinstance(value, bool):
        raise ValueError("Invalid numeric value")
    if not isinstance(value, (int, float)):
        raise ValueError("Invalid numeric value")
    value = float(value)
    if not math.isfinite(value):
        raise ValueError("Nonfinite numeric value")
    if value == 0:
        # Negative zero equals zero but prints as -0.0, which would change the manifest.
        value = 0.0
    assert math.isfinite(value)
    return value


def create_manifest(data):
    canonical = canonical_snapshot(data)
    tables = {}
    for table in PRIMARY_KEYS:
        rows = canonical["tables"][table]
        digest = hashlib.sha256(canonical_json(rows).encode("utf-8")).hexdigest()
        tables[table] = {"count": len(rows), "sha256": digest}
    assert set(tables) == set(PRIMARY_KEYS)
    return {"tables": tables}


def verify_snapshot(data, manifest):
    return create_manifest(data) == manifest


def parse_json(text):
    def unique_object(pairs):
        # A duplicate key would let two readers see different values, so it is an error.
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError("Duplicate JSON key")
            result[key] = value
        return result

    return json.loads(text, object_pairs_hook=unique_object)


def read_json(path):
    return parse_json(Path(path).read_text(encoding="utf-8"))


def require_distinct_paths(source, output):
    source, output = Path(source), Path(output)
    if source.resolve() == output.resolve():
        raise ValueError("Output must not overwrite an input file")
    # A hard link has a different path but the same file, so compare the files too.
    if source.exists():
        if output.exists():
            if os.path.samefile(source, output):
                raise ValueError("Output must not overwrite an input file")


def write_private_json(path, value):
    path = Path(path)
    # mkstemp creates the file with mode 0600, and the rename replaces the output atomically.
    descriptor, temporary = tempfile.mkstemp(prefix=".snapshot-", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
            stream.write(canonical_json(value) + "\n")
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def database_tables(connection, allow_managed=False):
    managed = MANAGED_TABLES if allow_managed else set()
    tables = []
    rows = connection.execute("SELECT name FROM sqlite_master WHERE type='table'")
    for row in rows:
        name = row[0]
        if name.startswith("sqlite_"):
            continue
        if name in managed:
            continue
        tables.append(name)
    for table in tables:
        if table not in PRIMARY_KEYS:
            raise ValueError("Unsupported database table")
    return tables


def validate_database(connection, allow_managed=False):
    if set(database_tables(connection, allow_managed=allow_managed)) != set(PRIMARY_KEYS):
        raise ValueError("Database must contain exactly the seven supported tables")
    for table, primary_key in PRIMARY_KEYS.items():
        # The table name is one of our constants, never input, so quoting it is safe.
        columns = connection.execute(f'PRAGMA table_info("{table}")').fetchall()
        for column in columns:
            if column[1] not in COLUMNS[table]:
                raise ValueError("Unsupported database column")
        # Column 5 of table_info is the column's position in the primary key, or 0.
        key_columns = sorted(columns, key=lambda column: column[5])
        actual_key = tuple(column[1] for column in key_columns if column[5])
        if actual_key != primary_key:
            raise ValueError("Unexpected database primary key")


def execute_schema(connection, text):
    # Statements are split by SQLite's own completeness test, so a ";" inside a string or a
    # trigger body does not end a statement early.
    statement = ""
    for character in text:
        statement += character
        if character == ";" and sqlite3.complete_statement(statement):
            connection.execute(statement)
            statement = ""
    if statement.strip():
        connection.execute(statement)


def sqlite_import(snapshot_path, database_path, schema_path):
    data = canonical_snapshot(read_json(snapshot_path))
    schema = Path(schema_path).read_text(encoding="utf-8")
    path = Path(database_path)
    sqlite_import_create_private_file(path)
    connection = sqlite3.connect(path)
    try:
        connection.execute("PRAGMA foreign_keys = ON")
        connection.execute("BEGIN IMMEDIATE")
        for table in database_tables(connection):
            if connection.execute(f'SELECT 1 FROM "{table}" LIMIT 1').fetchone():
                raise ValueError("Refusing populated destination database")
        execute_schema(connection, schema)
        validate_database(connection)
        for table in PRIMARY_KEYS:
            for row in data["tables"][table]:
                sqlite_import_insert_row(connection, table, row)
        if connection.execute("PRAGMA foreign_key_check").fetchone():
            raise ValueError("Database foreign key validation failed")
        connection.commit()
    except BaseException:
        # Any failure, including an interrupt, leaves the destination as it was.
        connection.rollback()
        raise
    finally:
        connection.close()


def sqlite_import_create_private_file(path):
    """Create the database file with mode 0600 before SQLite opens it, then enforce the mode."""
    if not path.exists():
        descriptor = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, PRIVATE_FILE_MODE)
        os.close(descriptor)
    os.chmod(path, PRIVATE_FILE_MODE)


def sqlite_import_insert_row(connection, table, row):
    assert table in PRIMARY_KEYS
    columns = sorted(row)
    assert len(columns) <= STATEMENT_BINDS_MAX
    # Column names come from the validated column set, never from the snapshot's free text.
    names = ",".join(f'"{column}"' for column in columns)
    binds = ",".join("?" for _ in columns)
    values = []
    for column in columns:
        if column == "metadata":
            # Metadata is stored as JSON text, so even a JSON string stays a string.
            values.append(canonical_json(row[column]))
        else:
            values.append(row[column])
    assert len(values) == len(columns)
    connection.execute(f'INSERT INTO "{table}" ({names}) VALUES ({binds})', values)


def sqlite_export(database_path, output_path):
    require_distinct_paths(database_path, output_path)
    path = Path(database_path).resolve()
    # Read-only mode refuses to create a missing database and cannot change an existing one.
    connection = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)
    try:
        connection.execute("BEGIN")
        validate_database(connection, allow_managed=True)
        for table in PRIMARY_KEYS:
            if connection.execute(f'PRAGMA foreign_key_check("{table}")').fetchone():
                raise ValueError("Database foreign key validation failed")
        tables = {}
        for table in PRIMARY_KEYS:
            tables[table] = sqlite_export_table_rows(connection, table)
        write_private_json(output_path, canonical_snapshot({"tables": tables}))
    finally:
        connection.close()


def sqlite_export_table_rows(connection, table):
    assert table in PRIMARY_KEYS
    cursor = connection.execute(f'SELECT * FROM "{table}"')
    columns = [column[0] for column in cursor.description]
    rows = []
    for record in cursor:
        if len(rows) >= TABLE_ROWS_MAX:
            raise ValueError("Database table has too many rows")
        row = dict(zip(columns, record))
        if "metadata" in row and row["metadata"] is not None:
            row["metadata"] = parse_json(row["metadata"])
        rows.append(row)
    return rows


class PrivateArgumentParser(argparse.ArgumentParser):
    def error(self, message):
        # The default message echoes the arguments, which may be private paths.
        self.exit(2, "Invalid snapshot command arguments; use --help for usage.\n")


def main(argv=None):
    parser = PrivateArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for command, arguments in {
        "manifest": ("snapshot", "output"),
        "verify": ("snapshot", "manifest"),
        "sqlite-import": ("snapshot", "database", "schema"),
        "sqlite-export": ("database", "output"),
    }.items():
        child = commands.add_parser(command)
        for argument in arguments:
            child.add_argument(argument)
    args = parser.parse_args(argv)
    try:
        if args.command == "manifest":
            require_distinct_paths(args.snapshot, args.output)
            write_private_json(args.output, create_manifest(read_json(args.snapshot)))
        elif args.command == "verify":
            if not verify_snapshot(read_json(args.snapshot), read_json(args.manifest)):
                raise ValueError("Snapshot verification failed")
        elif args.command == "sqlite-import":
            sqlite_import(args.snapshot, args.database, args.schema)
        else:
            assert args.command == "sqlite-export"
            sqlite_export(args.database, args.output)
    except (OSError, ValueError, TypeError, OverflowError, sqlite3.Error):
        # The message is deliberately generic: details could expose private values or paths.
        print("Snapshot operation failed; check inputs and destination integrity.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
