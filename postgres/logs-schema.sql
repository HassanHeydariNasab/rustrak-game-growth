BEGIN;

-- Run in the Rustrak database as its owner or a database administrator.
DO $$
BEGIN
    EXECUTE format('GRANT CONNECT ON DATABASE %I TO game_growth', current_database());
END;
$$;
CREATE SCHEMA IF NOT EXISTS game_growth AUTHORIZATION game_growth;
SET LOCAL search_path = game_growth, pg_catalog;

CREATE OR REPLACE FUNCTION supported_platform(platform text) RETURNS boolean
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $$
    SELECT platform IN ('android', 'web', 'editor', 'ios', 'windows', 'macos', 'linux', 'bsd', 'visionos')
$$;

CREATE OR REPLACE FUNCTION unixepoch() RETURNS bigint LANGUAGE sql STABLE AS $$
    SELECT floor(extract(epoch FROM statement_timestamp()))::bigint
$$;
CREATE OR REPLACE FUNCTION utc_today() RETURNS bigint LANGUAGE sql STABLE AS $$
    SELECT unixepoch() / 86400 * 86400
$$;

CREATE TABLE IF NOT EXISTS acquisition (
    project_id bigint NOT NULL,
    platform text NOT NULL,
    player_id text NOT NULL,
    first_seen bigint NOT NULL,
    first_event_id text NOT NULL,
    source text NOT NULL,
    campaign text NOT NULL,
    PRIMARY KEY (project_id, platform, player_id)
);
CREATE INDEX IF NOT EXISTS acquisition_window ON acquisition(project_id, first_seen);

CREATE TABLE IF NOT EXISTS finance (
    project_id bigint NOT NULL,
    record_id text NOT NULL,
    platform text NOT NULL,
    player_id text NOT NULL,
    kind text NOT NULL,
    occurred_at bigint NOT NULL,
    created_at bigint NOT NULL DEFAULT unixepoch(),
    source text NOT NULL,
    campaign text NOT NULL,
    currency text NOT NULL,
    micros bigint NOT NULL,
    PRIMARY KEY (project_id, record_id)
);
CREATE INDEX IF NOT EXISTS finance_window ON finance(project_id, currency, occurred_at);
CREATE INDEX IF NOT EXISTS finance_retention ON finance(created_at);

CREATE TABLE IF NOT EXISTS config_revisions (
    project_id bigint NOT NULL,
    revision bigint NOT NULL,
    document text NOT NULL,
    note text NOT NULL,
    published_at bigint NOT NULL DEFAULT unixepoch(),
    PRIMARY KEY (project_id, revision)
);
CREATE TABLE IF NOT EXISTS experiments (
    project_id bigint NOT NULL,
    experiment_key text NOT NULL,
    parameter text NOT NULL,
    platform text NOT NULL,
    build text NOT NULL,
    traffic integer NOT NULL,
    control text NOT NULL,
    treatment text NOT NULL,
    state text NOT NULL DEFAULT 'running',
    started_at bigint NOT NULL DEFAULT unixepoch(),
    ended_at bigint,
    PRIMARY KEY (project_id, experiment_key)
);
CREATE UNIQUE INDEX IF NOT EXISTS experiments_open_parameter ON experiments(project_id, parameter) WHERE state <> 'ended';

CREATE TABLE IF NOT EXISTS experiment_exposures (
    project_id bigint NOT NULL,
    experiment_key text NOT NULL,
    platform text NOT NULL,
    player_id text NOT NULL,
    variant text NOT NULL,
    created_at bigint NOT NULL DEFAULT unixepoch(),
    PRIMARY KEY (project_id, experiment_key, platform, player_id),
    FOREIGN KEY (project_id, experiment_key) REFERENCES experiments(project_id, experiment_key)
);
CREATE INDEX IF NOT EXISTS experiment_exposure_retention ON experiment_exposures(created_at);

CREATE INDEX IF NOT EXISTS game_growth_logs_event ON public.logs (
    project_id, (attributes->'event_id'->>'value'), ingested_at, id
) WHERE attributes->'telemetry.source'->>'value' IN ('landing', 'gameplay');

-- Look up a bounded set of event IDs against the log index without running
-- the full gameplay report or granting the service access to public.logs.
CREATE OR REPLACE VIEW event_receipts AS
SELECT project_id, attributes->'platform'->>'value' AS platform,
       attributes->'player_id'->>'value' AS player_id,
       attributes->'event_id'->>'value' AS event_id
FROM public.logs
WHERE attributes->'telemetry.source'->>'value' IN ('landing', 'gameplay');
GRANT SELECT ON event_receipts TO game_growth;

-- Any queued event may be submitted on a later launch.
CREATE OR REPLACE FUNCTION event_time(logged timestamptz, fields jsonb)
RETURNS timestamptz LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN fields->'telemetry.source'->>'value' IN ('landing', 'gameplay') AND fields->'occurred_at'->>'value' ~ '^[0-9]{10}$'
        THEN greatest(logged - interval '720 hours',
                      least(logged, to_timestamp((fields->'occurred_at'->>'value')::bigint)))
        ELSE logged END
$$;

-- Keep first touch after Rustrak expires the underlying log. Only the
-- acquisition fact is written here, and the trigger ignores other logs.
CREATE OR REPLACE FUNCTION capture_first_session() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, game_growth AS $$
DECLARE
    platform_value text := NEW.attributes->'platform'->>'value';
    player_value text := NEW.attributes->'player_id'->>'value';
    event_value text := NEW.attributes->'event_id'->>'value';
BEGIN
    IF supported_platform(platform_value)
        AND player_value ~ '^[A-Za-z0-9_:.-]{1,96}$'
        AND event_value ~ '^[A-Za-z0-9_:.-]{1,96}$'
        AND (NEW.attributes->'session_id'->>'value') ~ '^[A-Za-z0-9_:.-]{1,96}$' THEN
        INSERT INTO acquisition (project_id, platform, player_id, first_seen, first_event_id, source, campaign)
        VALUES (NEW.project_id, platform_value, player_value, floor(extract(epoch FROM event_time(NEW."timestamp", NEW.attributes)))::bigint,
                event_value, left(coalesce(NEW.attributes->'source'->>'value', ''), 120),
                left(coalesce(NEW.attributes->'campaign'->>'value', ''), 120))
        ON CONFLICT (project_id, platform, player_id) DO UPDATE
        SET first_seen = excluded.first_seen, first_event_id = excluded.first_event_id,
            source = excluded.source, campaign = excluded.campaign
        WHERE (excluded.first_seen, excluded.first_event_id) < (acquisition.first_seen, acquisition.first_event_id);
    END IF;
    RETURN NULL;
END;
$$;
CREATE OR REPLACE TRIGGER game_growth_first_session AFTER INSERT ON public.logs FOR EACH ROW
    WHEN (NEW.body = 'session_start' AND NEW.attributes->'telemetry.source'->>'value' = 'gameplay')
    EXECUTE FUNCTION capture_first_session();

GRANT USAGE ON SCHEMA game_growth TO game_growth;
GRANT SELECT ON acquisition TO game_growth;
GRANT SELECT, INSERT, UPDATE, DELETE ON finance, config_revisions, experiments, experiment_exposures TO game_growth;

DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'game_growth_reader') THEN
        CREATE ROLE game_growth_reader NOLOGIN;
    END IF;
END $$;
GRANT game_growth_reader TO game_growth;
GRANT USAGE ON SCHEMA game_growth TO game_growth_reader;

-- Apply the validated, project-specific SELECT to one event at a time.
CREATE OR REPLACE FUNCTION apply_event_sql(project bigint, event_kind text, fields jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
DECLARE
    statement text := nullif(current_setting('game_growth.transformation', true), '');
    transformed jsonb;
BEGIN
    IF statement IS NULL OR project::text IS DISTINCT FROM current_setting('game_growth.project_id', true) THEN
        RETURN fields;
    END IF;
    EXECUTE 'WITH event AS (SELECT $1 AS kind, $2 AS attributes)
        SELECT output.attributes FROM (' || statement || E'\n) AS output'
        INTO STRICT transformed USING event_kind, fields;
    IF jsonb_typeof(transformed) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Event transformation must return a JSON object as attributes';
    END IF;
    RETURN transformed;
END;
$$;

-- A single event dataset for reports and read-only project SQL.
-- The restricted role can only see the project selected by the backend.
CREATE OR REPLACE VIEW events WITH (security_barrier = true) AS
WITH candidates AS (
    SELECT project_id, id, body AS kind, ingested_at, attributes,
        attributes->'telemetry.source'->>'value' AS event_source,
        attributes->'event_id'->>'value' AS event_id,
        event_time("timestamp", attributes) AS occurred_at,
        attributes->'platform'->>'value' AS platform,
        attributes->'player_id'->>'value' AS player_id,
        attributes->'session_id'->>'value' AS session_id
    FROM public.logs
    WHERE attributes->'telemetry.source'->>'value' IN ('landing', 'gameplay')
      AND (current_user <> 'game_growth_reader'
           OR project_id = nullif(current_setting('game_growth.project_id', true), '')::bigint)
), deduplicated AS (
    SELECT DISTINCT ON (project_id, event_source,
        CASE WHEN event_id ~ '^[A-Za-z0-9_:.-]{1,96}$' THEN 'event:' || event_id ELSE 'log:' || id::text END) *
    FROM candidates
    WHERE event_source = 'landing'
       OR kind NOT IN ('session_start', 'session_end', 'progression', 'tutorial_start', 'tutorial_complete', 'tutorial_skip')
       OR (event_id ~ '^[A-Za-z0-9_:.-]{1,96}$'
           AND player_id ~ '^[A-Za-z0-9_:.-]{1,96}$'
           AND session_id ~ '^[A-Za-z0-9_:.-]{1,96}$'
           AND supported_platform(platform))
    ORDER BY project_id, event_source,
        CASE WHEN event_id ~ '^[A-Za-z0-9_:.-]{1,96}$' THEN 'event:' || event_id ELSE 'log:' || id::text END,
        ingested_at, id
), normalized AS (
    SELECT DISTINCT ON (project_id, event_source, platform, player_id,
        CASE WHEN event_source = 'gameplay' AND kind IN ('session_start', 'session_end') THEN kind ELSE '' END,
        CASE WHEN event_source = 'landing' THEN id::text
             WHEN kind IN ('session_start', 'session_end') THEN session_id
             WHEN event_id ~ '^[A-Za-z0-9_:.-]{1,96}$' THEN 'event:' || event_id ELSE 'log:' || id::text END) *
    FROM deduplicated
    ORDER BY project_id, event_source, platform, player_id,
        CASE WHEN event_source = 'gameplay' AND kind IN ('session_start', 'session_end') THEN kind ELSE '' END,
        CASE WHEN event_source = 'landing' THEN id::text
             WHEN kind IN ('session_start', 'session_end') THEN session_id
             WHEN event_id ~ '^[A-Za-z0-9_:.-]{1,96}$' THEN 'event:' || event_id ELSE 'log:' || id::text END,
        ingested_at, id
)
SELECT e.project_id, e.id, e.event_id, e.kind, e.event_source,
       e.occurred_at, e.ingested_at,
       CASE e.event_source WHEN 'gameplay' THEN coalesce(e.platform, e.attributes->'app.platform'->>'value') ELSE e.attributes->'app.platform'->>'value' END AS platform,
       CASE e.event_source WHEN 'gameplay' THEN coalesce(e.player_id, e.attributes->'player.id'->>'value', e.attributes->'user.id'->>'value') ELSE e.attributes->'player.id'->>'value' END AS player_id,
       CASE e.event_source WHEN 'gameplay' THEN e.session_id ELSE e.attributes->'marketing.session_id'->>'value' END AS session_id,
       CASE e.event_source WHEN 'gameplay' THEN left(coalesce(e.attributes->'source'->>'value', ''), 120)
                           ELSE coalesce(nullif(e.attributes->'utm_source'->>'value', ''),
                                         nullif(e.attributes->'marketing.referrer'->>'value', ''), 'direct') END AS source,
       CASE e.event_source WHEN 'gameplay' THEN left(coalesce(e.attributes->'campaign'->>'value', ''), 120)
                           ELSE e.attributes->'utm_campaign'->>'value' END AS campaign,
       to_timestamp(a.first_seen) AS first_seen,
       e.attributes->'installer'->>'value' AS installer,
       e.attributes->'marketing.referrer'->>'value' AS referrer,
       CASE e.event_source WHEN 'gameplay' THEN lower(replace(left(coalesce(e.attributes->'language'->>'value', ''), 120), '_', '-'))
                           ELSE e.attributes->'language'->>'value' END AS language,
       CASE e.event_source WHEN 'gameplay' THEN left(coalesce(e.attributes->'os'->>'value', ''), 120) ELSE e.attributes->'os'->>'value' END AS os,
       CASE e.event_source WHEN 'gameplay' THEN left(coalesce(e.attributes->'browser'->>'value', ''), 120) ELSE e.attributes->'browser'->>'value' END AS browser,
       CASE e.event_source WHEN 'gameplay' THEN left(coalesce(e.attributes->'device'->>'value', ''), 120) ELSE e.attributes->'device'->>'value' END AS device,
       CASE WHEN e.event_source = 'landing' THEN e.attributes->'country'->>'value'
            WHEN e.attributes->'country'->>'value' ~ '^[A-Za-z]{2}$' THEN upper(e.attributes->'country'->>'value')
            ELSE '' END AS country,
       e.attributes->'ip_address'->>'value' AS ip_address,
       e.attributes->'placement'->>'value' AS placement,
       e.attributes->'page_path'->>'value' AS page_path,
       e.attributes->'target_path'->>'value' AS target_path,
       CASE e.event_source WHEN 'gameplay' THEN left(coalesce(e.attributes->'build'->>'value', ''), 120) ELSE e.attributes->'build'->>'value' END AS build,
       left(payload.attributes->'category'->>'value', 120) AS category,
       left(payload.attributes->'subcategory'->>'value', 120) AS subcategory,
       payload.attributes->'status'->>'value' AS status,
       CASE WHEN payload.attributes->'attempt_id'->>'value' ~ '^[A-Za-z0-9_:.-]{1,96}$'
            THEN payload.attributes->'attempt_id'->>'value' END AS attempt_id,
       CASE WHEN payload.attributes->'duration_s'->>'value' ~ '^[0-9]{1,5}$'
            THEN least((payload.attributes->'duration_s'->>'value')::bigint, 86400)
            ELSE 0 END AS duration_s,
       CASE WHEN jsonb_typeof(payload.attributes->'value'->'value') = 'number'
            THEN (payload.attributes->'value'->>'value')::numeric END AS value,
       CASE WHEN current_user <> 'game_growth_reader' OR pg_column_size(payload.attributes) <= 16384
            THEN payload.attributes END AS attributes,
       left(payload.attributes->'result'->>'value', 120) AS result
FROM normalized e
CROSS JOIN LATERAL (SELECT apply_event_sql(e.project_id, e.kind, e.attributes) AS attributes OFFSET 0) payload
LEFT JOIN acquisition a ON e.event_source = 'gameplay'
    AND a.project_id = e.project_id AND a.platform = e.platform AND a.player_id = e.player_id;

GRANT SELECT ON events TO game_growth, game_growth_reader;

COMMIT;
