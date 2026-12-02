BEGIN;

SET LOCAL search_path = pg_catalog;

CREATE OR REPLACE VIEW game_growth.gameplay AS
WITH candidates AS (
    SELECT project_id, id,
        attributes->'event_id'->>'value' AS event_id,
        attributes->'session_id'->>'value' AS session_id,
        attributes->'player_id'->>'value' AS player_id,
        attributes->'platform'->>'value' AS platform,
        body AS kind,
        floor(extract(epoch FROM "timestamp"))::bigint AS occurred_at,
        ingested_at,
        left(coalesce(attributes->'source'->>'value', ''), 120) AS source,
        left(coalesce(attributes->'campaign'->>'value', ''), 120) AS campaign,
        left(coalesce(attributes->'build'->>'value', ''), 120) AS build,
        left(coalesce(attributes->'device'->>'value', ''), 120) AS device,
        left(coalesce(attributes->'os'->>'value', ''), 120) AS os,
        left(coalesce(attributes->'browser'->>'value', ''), 120) AS browser,
        left(coalesce(attributes->'level'->>'value', ''), 96) AS level,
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
      AND body IN ('session_start', 'session_end', 'tutorial_start', 'tutorial_complete', 'progression')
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
    source, campaign, build, device, os, browser, level, duration_s, country, language,
    status, category, subcategory, attempt_id, attributes
FROM events
ORDER BY project_id, platform, player_id,
    CASE WHEN kind IN ('session_start', 'session_end') THEN kind ELSE '' END,
    CASE WHEN kind IN ('session_start', 'session_end') THEN session_id ELSE event_id END,
    ingested_at, id;

CREATE OR REPLACE VIEW game_growth.widget_gameplay WITH (security_barrier = true) AS
SELECT event_id, player_id, session_id, platform, kind, occurred_at,
       source, campaign, build, device, os, browser, level, duration_s, country, language,
       status, category, subcategory, attempt_id, attributes
FROM game_growth.gameplay
WHERE project_id = nullif(current_setting('game_growth.widget_project', true), '')::bigint;

COMMIT;
