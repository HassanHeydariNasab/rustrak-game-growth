#!/usr/bin/env python3
"""Import a consistent SQLite snapshot into a dedicated, initialized PostgreSQL database."""
import argparse
import json
import sqlite3
import subprocess
from contextlib import closing
from pathlib import Path

GROWTH_TABLES = {"gameplay", "acquisition", "finance", "config_revisions", "experiments", "experiment_exposures"}
CORE_ONLY = {"_sqlx_migrations", "sqlite_sequence", "issue_numeric_id_counter"}


def identifier(text):
    return '"' + text.replace('"', '""') + '"'


def literal(value, data_type=None):
    if value is None:
        return "NULL"
    if data_type == "boolean":
        if value not in (0, 1, False, True):
            raise ValueError("Unexpected SQLite Boolean")
        return "TRUE" if value else "FALSE"
    if isinstance(value, bytes) and data_type == "uuid" and len(value) == 16:
        return literal(value.hex())
    if isinstance(value, bytes):
        return f"decode('{value.hex()}', 'hex')"
    if isinstance(value, (int, float)):
        return str(value)
    return "'" + value.replace("'", "''") + "'"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kind", choices=("core", "growth"))
    parser.add_argument("snapshot", type=Path)
    parser.add_argument("container")
    parser.add_argument("role")
    parser.add_argument("database")
    args = parser.parse_args()
    command = ["docker", "exec", "-i", args.container, "psql", "-XqAt", "--no-password",
               "-v", "ON_ERROR_STOP=1", "-U", args.role, "-d", args.database]

    def pg(sql):
        return subprocess.run(command, text=True, input=sql, capture_output=True, check=True).stdout.strip()

    fields = json.loads(pg("""
        SELECT coalesce(json_agg(c ORDER BY ordinal_position), '[]'::json)
        FROM (
          SELECT table_name, column_name, ordinal_position, data_type, column_default, is_identity, is_generated
          FROM information_schema.columns WHERE table_schema = 'public'
        ) c;
    """))
    if not fields:
        raise RuntimeError("Initialize the destination schema before importing")
    columns = {}
    for field in fields:
        columns.setdefault(field["table_name"], {})[field["column_name"]] = field

    with closing(sqlite3.connect(args.snapshot.resolve().as_uri() + "?mode=ro", uri=True)) as source:
        source_tables = {row[0] for row in source.execute("SELECT name FROM sqlite_schema WHERE type = 'table'")}
        if args.kind == "growth":
            if not GROWTH_TABLES <= source_tables or not GROWTH_TABLES <= set(columns):
                raise RuntimeError("Game Growth schemas do not match")
            tables = GROWTH_TABLES
            dependencies = {("gameplay", "acquisition"), ("experiment_exposures", "experiments")}
        else:
            if not {"_sqlx_migrations", "projects", "users"} <= set(columns):
                raise RuntimeError("Rustrak schema is missing")
            tables = source_tables - CORE_ONLY
            dependencies = set(map(tuple, json.loads(pg("""
                SELECT coalesce(json_agg(json_build_array(c.relname,p.relname)), '[]'::json)
                FROM pg_constraint k JOIN pg_class c ON c.oid=k.conrelid
                JOIN pg_class p ON p.oid=k.confrelid
                JOIN pg_namespace n ON n.oid=c.relnamespace WHERE k.contype='f' AND n.nspname='public';
            """))))
        expected = {}
        for table in tables:
            count = source.execute(f"SELECT count(*) FROM {identifier(table)}").fetchone()[0]
            if table not in columns:
                if count:
                    raise RuntimeError(f"Missing target for {table} ({count} rows)")
                continue
            expected[table] = count

        remaining = set(expected)
        ordered = []
        while remaining:
            ready = {table for table in remaining if not any(child == table and parent in remaining
                     and child != parent for child, parent in dependencies)}
            if not ready:
                raise RuntimeError("Cyclic target foreign keys need an explicit import order")
            ordered.extend(sorted(ready))
            remaining -= ready

        sql = ["BEGIN;", "SET LOCAL standard_conforming_strings = on;", "SET LOCAL TIME ZONE 'UTC';"]
        # The destination can contain Rustrak's default installation and
        # scheduler rows, while application data belongs to the snapshot alone.
        seeds = {"installation", "scheduled_jobs", "schema_info"} if args.kind == "core" else set()
        for table in sorted(set(ordered) - seeds):
            sql.append(f"DO $$ BEGIN IF EXISTS (SELECT 1 FROM {identifier(table)}) "
                       f"THEN RAISE EXCEPTION 'target table {table} is already populated'; END IF; END $$;")
        sql.append("TRUNCATE " + ", ".join(map(identifier, ordered)) + " RESTART IDENTITY;")
        for table in ordered:
            desc = source.execute(f"PRAGMA table_info({identifier(table)})").fetchall()
            source_fields = [row[1] for row in desc]
            unmapped = {name for name in source_fields if name not in columns[table]}
            if unmapped and expected[table]:
                raise RuntimeError(f"Unmapped SQLite columns in {table}: {sorted(unmapped)}")
            fields = [name for name in source_fields
                      if name in columns[table] and columns[table][name]["is_generated"] == "NEVER"]
            if expected[table]:
                names = ", ".join(map(identifier, fields))
                cursor = source.execute(f"SELECT {names} FROM {identifier(table)}")
                while rows := cursor.fetchmany(250):
                    values = ",\n".join("(" + ", ".join(
                        literal(value, columns[table][field]["data_type"])
                        for field, value in zip(fields, row, strict=True)
                    ) + ")" for row in rows)
                    sql.append(f"INSERT INTO {identifier(table)} ({names}) OVERRIDING SYSTEM VALUE VALUES {values};")
        if args.kind == "core":
            seqs = dict(source.execute("SELECT name, seq FROM sqlite_sequence"))
            numeric_id = source.execute("SELECT value FROM issue_numeric_id_counter").fetchone()[0]
            for table in ordered:
                for name, col in columns[table].items():
                    if col["is_identity"] != "YES" and not (col["column_default"] or "").startswith("nextval("):
                        continue
                    historical = numeric_id if (table, name) == ("issues", "numeric_id") else seqs.get(table, 0)
                    sql.append(f"""SELECT setval(pg_get_serial_sequence({literal(identifier(table))}, {literal(name)}),
                        greatest(1, coalesce(max({identifier(name)}),0), {historical}),
                        greatest(coalesce(max({identifier(name)}),0), {historical}) > 0) FROM {identifier(table)};""")
        for table, count in expected.items():
            sql.append(f"DO $$ BEGIN IF (SELECT count(*) FROM {identifier(table)}) <> {count} "
                       f"THEN RAISE EXCEPTION 'row count mismatch for {table}'; END IF; END $$;")
        sql.append("COMMIT;")

    try:
        pg("\n".join(sql))
    except subprocess.CalledProcessError as error:
        # PostgreSQL errors can contain real row contents. Print the SQLSTATE
        # category via its first line only, with details kept off stdout.
        raise SystemExit((error.stderr or "PostgreSQL import failed").splitlines()[0])
    print(f"{args.kind}: verified {sum(expected.values())} rows across {len(expected)} tables")


if __name__ == "__main__":
    main()
