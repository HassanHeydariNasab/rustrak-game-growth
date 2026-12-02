#!/usr/bin/env python3
"""Copy the stopped legacy Game Growth database into Rustrak PostgreSQL."""
import argparse
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("container")
parser.add_argument("role", help="PostgreSQL administrator")
parser.add_argument("--source", default="game_growth")
parser.add_argument("--target", default="rustrak_core")
args = parser.parse_args()
tables = ("gameplay", "acquisition", "finance", "config_revisions", "experiments", "experiment_exposures")
if args.source == args.target:
    parser.error("Source and target databases must differ.")

def psql(database):
    return ["docker", "exec", "-i", args.container, "psql", "-Xq", "-v", "ON_ERROR_STOP=1",
            "-U", args.role, "-d", database]

selects = [
    f"SELECT '{table}' AS entity, to_jsonb(row) AS record FROM public.{table} row"
    if table != "gameplay" else
    """SELECT 'gameplay' AS entity, to_jsonb(row) ||
       jsonb_build_object('ip_address', host(row.ip_address)) AS record FROM public.gameplay row"""
    for table in tables
]
export = "COPY (" + " UNION ALL ".join(selects) + ") TO STDOUT WITH (FORMAT csv);"
direct = r"""
INSERT INTO public.logs (id, project_id, dedupe_key, level, severity_number, body, attributes, "timestamp", ingested_at)
SELECT gen_random_uuid(), rows.project_id, 'gameplay-migration:' || rows.event_id, 'info', 9, rows.kind,
       (SELECT jsonb_object_agg(name, jsonb_build_object('type', CASE jsonb_typeof(value)
             WHEN 'boolean' THEN 'boolean'
             WHEN 'number' THEN CASE WHEN value::text ~ '^-?[0-9]+$' THEN 'integer' ELSE 'double' END
             ELSE 'string' END, 'value', value))
        FROM jsonb_each(src.record) AS f(name, value) WHERE value <> 'null'::jsonb)
       || jsonb_build_object('telemetry.source', jsonb_build_object('type', 'string', 'value', 'gameplay'),
                              'app.platform', jsonb_build_object('type', 'string', 'value', rows.platform)),
       to_timestamp(rows.occurred_at), to_timestamp(rows.created_at)
FROM staging src
CROSS JOIN LATERAL jsonb_to_record(src.record) AS rows(
    project_id integer, event_id text, kind text, platform text, occurred_at bigint, created_at bigint)
WHERE src.entity = 'gameplay' AND NOT EXISTS (
    SELECT 1 FROM public.logs l WHERE l.project_id = rows.project_id
      AND l.attributes->'telemetry.source'->>'value' = 'gameplay'
      AND l.attributes->'event_id'->>'value' = rows.event_id
)
ON CONFLICT (project_id, dedupe_key) WHERE dedupe_key IS NOT NULL DO NOTHING;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM staging s WHERE entity = 'gameplay' AND NOT EXISTS (
        SELECT 1 FROM public.logs l
        WHERE l.project_id = (s.record->>'project_id')::integer
          AND l.attributes->'telemetry.source'->>'value' = 'gameplay'
          AND l.attributes->'event_id'->>'value' = s.record->>'event_id'
    )) THEN
        RAISE EXCEPTION 'Missing gameplay log after migration';
    END IF;
END;
$$;
"""
first_touch = """
ON CONFLICT (project_id, platform, player_id) DO UPDATE SET
    first_seen = excluded.first_seen, first_event_id = excluded.first_event_id,
    source = excluded.source, campaign = excluded.campaign
WHERE (excluded.first_seen, excluded.first_event_id) < (acquisition.first_seen, acquisition.first_event_id);
"""
checks = {
    "acquisition": "d.project_id = s.project_id AND d.platform = s.platform AND d.player_id = s.player_id "
                   "AND (d.first_seen, d.first_event_id) <= (s.first_seen, s.first_event_id)",
    "finance": "d.project_id = s.project_id AND d.record_id = s.record_id",
    "config_revisions": "d.project_id = s.project_id AND d.revision = s.revision",
    "experiments": "d.project_id = s.project_id AND d.experiment_key = s.experiment_key",
    "experiment_exposures": "d.project_id = s.project_id AND d.experiment_key = s.experiment_key "
                            "AND d.platform = s.platform AND d.player_id = s.player_id",
}
with tempfile.TemporaryFile() as snapshot, tempfile.TemporaryFile() as transaction:
    subprocess.run(psql(args.source), input=export.encode(), stdout=snapshot, check=True)
    snapshot.seek(0)
    transaction.write(b"BEGIN;\nCREATE TEMP TABLE staging (entity text, record jsonb);\n"
                      b"\\copy staging FROM STDIN WITH (FORMAT csv)\n")
    while data := snapshot.read(1024 * 1024):
        transaction.write(data)
    transaction.write(b"\\.\n")
    transaction.write(direct.encode())
    for table in tables[1:]:
        insert = f"""
INSERT INTO game_growth.{table}
SELECT (jsonb_populate_record(NULL::game_growth.{table}, record)).*
FROM staging WHERE entity = '{table}'
"""
        transaction.write((insert + (first_touch if table == "acquisition" else "ON CONFLICT DO NOTHING;\n")).encode())
        match = checks[table]
        if table != "acquisition":
            match += " AND to_jsonb(d) = entry.record"
        check = f"""
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM staging entry
        CROSS JOIN LATERAL jsonb_populate_record(NULL::game_growth.{table}, entry.record) AS s
        WHERE entry.entity = '{table}' AND NOT EXISTS (
            SELECT 1 FROM game_growth.{table} d WHERE {match}
        )) THEN
        RAISE EXCEPTION 'Conflicting or missing {table} rows after migration';
    END IF;
END;
$$;
"""
        transaction.write(check.encode())
    transaction.write(b"SELECT entity, count(*) AS verified_source_rows FROM staging GROUP BY entity ORDER BY entity;\nCOMMIT;\n")
    transaction.seek(0)
    subprocess.run(psql(args.target), stdin=transaction, check=True)
