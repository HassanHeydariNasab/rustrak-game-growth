BEGIN;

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
       source, campaign, build, device, os, browser, level, duration_s, country, language,
       status, category, subcategory, attempt_id
FROM game_growth.gameplay
WHERE project_id = nullif(current_setting('game_growth.widget_project', true), '')::bigint;

CREATE VIEW game_growth.widget_events WITH (security_barrier = true) AS
WITH project_logs AS (
    SELECT id, body AS kind, "timestamp" AS occurred_at, ingested_at, attributes,
           CASE WHEN attributes->'telemetry.source'->>'value' = 'gameplay' THEN 'gameplay' ELSE 'landing' END
               AS event_source
    FROM public.logs
    WHERE project_id = nullif(current_setting('game_growth.widget_project', true), '')::integer
      AND (attributes->'telemetry.source'->>'value' IN ('gameplay', 'landing')
           OR (body IN ('landing_view', 'web_play_click', 'android_download_click')
               AND attributes->'app.platform'->>'value' = 'web'))
)
SELECT id, kind, occurred_at, ingested_at, event_source,
       coalesce(attributes->'platform'->>'value', attributes->'app.platform'->>'value') AS platform,
       coalesce(attributes->'player_id'->>'value', attributes->'player.id'->>'value') AS player_id,
       coalesce(attributes->'session_id'->>'value', attributes->'marketing.session_id'->>'value') AS session_id,
       coalesce(attributes->'source'->>'value', attributes->'utm_source'->>'value') AS source,
       coalesce(attributes->'campaign'->>'value', attributes->'utm_campaign'->>'value') AS campaign,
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
       attributes->'mode'->>'value' AS mode,
       attributes->'pace'->>'value' AS pace,
       CASE WHEN jsonb_typeof(attributes->'duration_s'->'value') = 'number'
            THEN (attributes->'duration_s'->>'value')::numeric END AS duration_s,
       CASE WHEN jsonb_typeof(attributes->'value'->'value') = 'number'
            THEN (attributes->'value'->>'value')::numeric END AS value,
       CASE WHEN pg_column_size(attributes) <= 16384 THEN attributes END AS attributes
FROM project_logs;

GRANT SELECT ON game_growth.widget_events, game_growth.widget_gameplay, game_growth.widget_players
TO game_growth_widget;

COMMIT;
