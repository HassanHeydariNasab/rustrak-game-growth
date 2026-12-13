BEGIN;

-- Run in the Rustrak database as its owner or a database administrator.
DO $$
BEGIN
    EXECUTE format('GRANT CONNECT ON DATABASE %I TO game_growth', current_database());
END;
$$;
CREATE SCHEMA game_growth AUTHORIZATION game_growth;
SET LOCAL search_path = game_growth, pg_catalog;

CREATE FUNCTION unixepoch() RETURNS bigint LANGUAGE sql STABLE AS $$
    SELECT floor(extract(epoch FROM statement_timestamp()))::bigint
$$;
CREATE FUNCTION utc_today() RETURNS bigint LANGUAGE sql STABLE AS $$
    SELECT unixepoch() / 86400 * 86400
$$;

CREATE TABLE acquisition (
    project_id bigint NOT NULL,
    platform text NOT NULL,
    player_id text NOT NULL,
    first_seen bigint NOT NULL,
    first_event_id text NOT NULL,
    source text NOT NULL,
    campaign text NOT NULL,
    PRIMARY KEY (project_id, platform, player_id)
);
CREATE INDEX acquisition_window ON acquisition(project_id, first_seen);

CREATE TABLE finance (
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
CREATE INDEX finance_window ON finance(project_id, currency, occurred_at);
CREATE INDEX finance_retention ON finance(created_at);

CREATE TABLE config_revisions (
    project_id bigint NOT NULL,
    revision bigint NOT NULL,
    document text NOT NULL,
    note text NOT NULL,
    published_at bigint NOT NULL DEFAULT unixepoch(),
    PRIMARY KEY (project_id, revision)
);
CREATE TABLE experiments (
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
CREATE UNIQUE INDEX experiments_open_parameter ON experiments(project_id, parameter) WHERE state <> 'ended';

CREATE TABLE experiment_exposures (
    project_id bigint NOT NULL,
    experiment_key text NOT NULL,
    platform text NOT NULL,
    player_id text NOT NULL,
    variant text NOT NULL,
    created_at bigint NOT NULL DEFAULT unixepoch(),
    PRIMARY KEY (project_id, experiment_key, platform, player_id),
    FOREIGN KEY (project_id, experiment_key) REFERENCES experiments(project_id, experiment_key)
);
CREATE INDEX experiment_exposure_retention ON experiment_exposures(created_at);

CREATE INDEX game_growth_logs_event ON public.logs (
    project_id, (attributes->'event_id'->>'value'), ingested_at, id
) WHERE attributes->'telemetry.source'->>'value' = 'gameplay';

-- Look up a bounded set of event IDs against the log index without running
-- the full gameplay report or granting the service access to public.logs.
CREATE VIEW session_receipts AS
SELECT project_id, attributes->'platform'->>'value' AS platform,
       attributes->'player_id'->>'value' AS player_id,
       attributes->'event_id'->>'value' AS event_id
FROM public.logs
WHERE attributes->'telemetry.source'->>'value' = 'gameplay'
  AND body IN ('session_start', 'session_end');
GRANT SELECT ON session_receipts TO game_growth;

-- A checkpoint may be submitted by the SDK on a later launch.
CREATE FUNCTION event_time(kind text, logged timestamptz, fields jsonb)
RETURNS timestamptz LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN kind IN ('session_start', 'session_end') AND fields->'occurred_at'->>'value' ~ '^[0-9]{10}$'
        THEN greatest(logged - interval '720 hours',
                      least(logged, to_timestamp((fields->'occurred_at'->>'value')::bigint)))
        ELSE logged END
$$;

-- The Rustrak project and log timestamps are authoritative. Public DSN
-- writers can send arbitrary attributes, so protect report casts and IDs.
CREATE VIEW gameplay AS
WITH candidates AS (
    SELECT project_id, id,
        attributes->'event_id'->>'value' AS event_id,
        attributes->'session_id'->>'value' AS session_id,
        attributes->'player_id'->>'value' AS player_id,
        attributes->'platform'->>'value' AS platform,
        body AS kind,
        floor(extract(epoch FROM event_time(body, "timestamp", attributes)))::bigint AS occurred_at,
        ingested_at,
        left(coalesce(attributes->'source'->>'value', ''), 120) AS source,
        left(coalesce(attributes->'campaign'->>'value', ''), 120) AS campaign,
        left(coalesce(attributes->'build'->>'value', ''), 120) AS build,
        left(coalesce(attributes->'device'->>'value', ''), 120) AS device,
        left(coalesce(attributes->'os'->>'value', ''), 120) AS os,
        left(coalesce(attributes->'browser'->>'value', ''), 120) AS browser,
        CASE WHEN attributes->'duration_s'->>'value' ~ '^[0-9]{1,5}$'
            THEN least((attributes->'duration_s'->>'value')::bigint, 86400)
            ELSE 0 END AS duration_s,
        CASE WHEN attributes->'country'->>'value' ~ '^[A-Za-z]{2}$'
            THEN upper(attributes->'country'->>'value') ELSE '' END AS country,
        lower(replace(left(coalesce(attributes->'language'->>'value', ''), 120), '_', '-')) AS language,
        CASE WHEN body = 'progression' AND attributes->'status'->>'value' IN ('START', 'COMPLETE', 'FAIL')
            THEN attributes->'status'->>'value' END AS status,
        left(attributes->'category'->>'value', 120) AS category,
        left(attributes->'subcategory'->>'value', 120) AS subcategory,
        CASE WHEN attributes->'attempt_id'->>'value' ~ '^[A-Za-z0-9_:.-]{1,96}$'
            THEN attributes->'attempt_id'->>'value' END AS attempt_id,
        attributes
    FROM public.logs
    WHERE attributes->'telemetry.source'->>'value' = 'gameplay'
      AND body IN ('session_start', 'session_end', 'progression', 'tutorial_start', 'tutorial_complete', 'tutorial_skip')
), events AS (
    SELECT DISTINCT ON (project_id, event_id) *
    FROM candidates
    WHERE event_id ~ '^[A-Za-z0-9_:.-]{1,96}$'
      AND player_id ~ '^[A-Za-z0-9_:.-]{1,96}$'
      AND session_id ~ '^[A-Za-z0-9_:.-]{1,96}$'
      AND platform IN ('android', 'web')
    ORDER BY project_id, event_id, ingested_at, id
)
SELECT DISTINCT ON (project_id, platform, player_id,
    CASE WHEN kind IN ('session_start', 'session_end') THEN kind ELSE '' END,
    CASE WHEN kind IN ('session_start', 'session_end') THEN session_id ELSE event_id END)
    project_id, event_id, player_id, session_id, platform, kind, occurred_at,
    source, campaign, build, device, os, browser, duration_s, country, language,
    status, category, subcategory, attempt_id, attributes
FROM events
ORDER BY project_id, platform, player_id,
    CASE WHEN kind IN ('session_start', 'session_end') THEN kind ELSE '' END,
    CASE WHEN kind IN ('session_start', 'session_end') THEN session_id ELSE event_id END,
    ingested_at, id;

-- Keep first touch after Rustrak expires the underlying log. Only the
-- acquisition fact is written here, and the trigger ignores other logs.
CREATE FUNCTION capture_first_session() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, game_growth AS $$
DECLARE
    platform_value text := NEW.attributes->'platform'->>'value';
    player_value text := NEW.attributes->'player_id'->>'value';
    event_value text := NEW.attributes->'event_id'->>'value';
BEGIN
    IF platform_value IN ('web', 'android')
        AND player_value ~ '^[A-Za-z0-9_:.-]{1,96}$'
        AND event_value ~ '^[A-Za-z0-9_:.-]{1,96}$'
        AND (NEW.attributes->'session_id'->>'value') ~ '^[A-Za-z0-9_:.-]{1,96}$' THEN
        INSERT INTO acquisition (project_id, platform, player_id, first_seen, first_event_id, source, campaign)
        VALUES (NEW.project_id, platform_value, player_value, floor(extract(epoch FROM event_time(NEW.body, NEW."timestamp", NEW.attributes)))::bigint,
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
CREATE TRIGGER game_growth_first_session AFTER INSERT ON public.logs FOR EACH ROW
    WHEN (NEW.body = 'session_start' AND NEW.attributes->'telemetry.source'->>'value' = 'gameplay')
    EXECUTE FUNCTION capture_first_session();

GRANT USAGE ON SCHEMA game_growth TO game_growth;
GRANT SELECT ON gameplay TO game_growth;
GRANT SELECT ON acquisition TO game_growth;
GRANT SELECT, INSERT, UPDATE, DELETE ON finance, config_revisions, experiments, experiment_exposures TO game_growth;

CREATE ROLE game_growth_widget NOLOGIN;
GRANT game_growth_widget TO game_growth;
GRANT USAGE ON SCHEMA game_growth TO game_growth_widget;

-- These views apply a second project boundary independently of user SQL.
CREATE VIEW game_growth.widget_players WITH (security_barrier = true) AS
SELECT platform, player_id, first_seen, source, campaign
FROM game_growth.acquisition
WHERE project_id = nullif(current_setting('game_growth.widget_project', true), '')::bigint;

CREATE VIEW game_growth.widget_gameplay WITH (security_barrier = true) AS
SELECT event_id, player_id, session_id, platform, kind, occurred_at,
       source, campaign, build, device, os, browser, duration_s, country, language,
       status, category, subcategory, attempt_id, attributes
FROM game_growth.gameplay
WHERE project_id = nullif(current_setting('game_growth.widget_project', true), '')::bigint;

CREATE VIEW game_growth.widget_events WITH (security_barrier = true) AS
WITH project_logs AS (
    SELECT id, body AS kind, game_growth.event_time(body, "timestamp", attributes) AS occurred_at, ingested_at, attributes,
           CASE WHEN attributes->'telemetry.source'->>'value' = 'gameplay' THEN 'gameplay' ELSE 'landing' END
               AS event_source
    FROM public.logs
    WHERE project_id = nullif(current_setting('game_growth.widget_project', true), '')::integer
      AND attributes->'telemetry.source'->>'value' IN ('landing', 'gameplay')
)
SELECT id, kind, occurred_at, ingested_at, event_source,
       CASE event_source WHEN 'gameplay' THEN coalesce(attributes->'platform'->>'value', attributes->'app.platform'->>'value')
                         ELSE attributes->'app.platform'->>'value' END AS platform,
       CASE event_source WHEN 'gameplay' THEN coalesce(attributes->'player_id'->>'value', attributes->'user.id'->>'value')
                         ELSE attributes->'player.id'->>'value' END AS player_id,
       CASE event_source WHEN 'gameplay' THEN attributes->'session_id'->>'value'
                         ELSE attributes->'marketing.session_id'->>'value' END AS session_id,
       CASE event_source WHEN 'gameplay' THEN attributes->'source'->>'value'
                         ELSE coalesce(nullif(attributes->'utm_source'->>'value', ''),
                                       nullif(attributes->'marketing.referrer'->>'value', ''), 'direct') END AS source,
       CASE event_source WHEN 'gameplay' THEN attributes->'campaign'->>'value'
                         ELSE attributes->'utm_campaign'->>'value' END AS campaign,
       attributes->'installer'->>'value' AS installer,
       attributes->'marketing.referrer'->>'value' AS referrer,
       attributes->'language'->>'value' AS language,
       attributes->'os'->>'value' AS os,
       attributes->'browser'->>'value' AS browser,
       attributes->'device'->>'value' AS device,
       attributes->'country'->>'value' AS country,
       attributes->'ip_address'->>'value' AS ip_address,
       attributes->'placement'->>'value' AS placement,
       attributes->'page_path'->>'value' AS page_path,
       attributes->'target_path'->>'value' AS target_path,
       attributes->'build'->>'value' AS build,
       attributes->'category'->>'value' AS category,
       attributes->'status'->>'value' AS status,
       attributes->'attempt_id'->>'value' AS attempt_id,
       CASE WHEN jsonb_typeof(attributes->'duration_s'->'value') = 'number'
            THEN (attributes->'duration_s'->>'value')::numeric END AS duration_s,
       CASE WHEN jsonb_typeof(attributes->'value'->'value') = 'number'
            THEN (attributes->'value'->>'value')::numeric END AS value,
       CASE WHEN pg_column_size(attributes) <= 16384 THEN attributes END AS attributes
FROM project_logs;

GRANT SELECT ON game_growth.widget_events, game_growth.widget_gameplay, game_growth.widget_players
TO game_growth_widget;

COMMIT;
