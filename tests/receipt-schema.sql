-- Run with psql in an empty disposable PostgreSQL database as an administrator.
\set ON_ERROR_STOP on
CREATE ROLE game_growth LOGIN;
CREATE TABLE public.logs (
    id bigserial PRIMARY KEY, project_id integer NOT NULL, body text NOT NULL,
    "timestamp" timestamptz NOT NULL DEFAULT now(), ingested_at timestamptz NOT NULL DEFAULT now(),
    attributes jsonb NOT NULL
);
\ir ../postgres/logs-schema.sql
INSERT INTO public.logs(project_id,body,attributes)
SELECT project_id, kind, jsonb_build_object(
    'telemetry.source', jsonb_build_object('value', source),
    'platform', jsonb_build_object('value', platform),
    'event_id', jsonb_build_object('value', event_id),
    'session_id', jsonb_build_object('value', 'session'),
    'player_id', jsonb_build_object('value', player_id),
    'occurred_at', jsonb_build_object('value', floor(extract(epoch FROM now()))::bigint - 3600),
    'game_growth.finalized', jsonb_build_object('type', 'boolean', 'value', true),
    'status', jsonb_build_object('value', 'COMPLETE'),
    'category', jsonb_build_object('value', 'level'))
FROM (VALUES
 (1,'session_start','gameplay','web','start','player'),
 (1,'progression','gameplay','web','match','player'),
 (1,'progression','gameplay','web','match','player'),
 (1,'tutorial_start','gameplay','web','tutorial','player'),
 (1,'tutorial_complete','gameplay','web','other-player','other'),
 (1,'session_end','gameplay','android','other-platform','player'),
 (2,'progression','gameplay','web','other-project','player'),
 (1,'landing_view','landing','web','landing','player'),
 (1,'landing_view','landing','web','landing','player'),
 (1,'web_ready','gameplay','web','ready','player')
) AS e(project_id,kind,source,platform,event_id,player_id);
SET ROLE game_growth;
DO $$
DECLARE received text[];
BEGIN
    SELECT array_agg(DISTINCT event_id ORDER BY event_id) INTO received
    FROM game_growth.event_receipts
    WHERE project_id = 1 AND platform = 'web' AND player_id = 'player'
      AND event_id = ANY(ARRAY['start','match','match','tutorial','missing','landing','other-project','other-platform','other-player']);
    ASSERT received = ARRAY['landing','match','start','tutorial'], 'Incorrect receipt isolation/deduplication';
    ASSERT (SELECT count(*) FROM game_growth.events WHERE project_id=1 AND event_id='match') = 1;
    ASSERT (SELECT occurred_at FROM game_growth.events WHERE event_id='match') < now() - interval '59 minutes';
END $$;
RESET ROLE;
BEGIN;
SET LOCAL ROLE game_growth_reader;
DO $$ BEGIN ASSERT (SELECT count(*) FROM game_growth.events) = 0; END $$;
SELECT set_config('game_growth.project_id', '1', true);
DO $$ BEGIN
    ASSERT (SELECT count(*) FROM game_growth.events WHERE project_id = 2) = 0;
    ASSERT (SELECT count(*) FROM game_growth.events WHERE event_id = 'match') = 1;
    ASSERT (SELECT count(*) FROM game_growth.events WHERE event_source = 'landing') = 1;
    ASSERT (SELECT count(*) FROM game_growth.events WHERE kind = 'web_ready') = 1;
END $$;
ROLLBACK;

-- The schema initializer is repeatable and preserves existing acquisitions.
\ir ../postgres/logs-schema.sql
DO $$ BEGIN
    ASSERT EXISTS (SELECT FROM game_growth.acquisition WHERE project_id=1 AND platform='web' AND player_id='player');
    ASSERT game_growth.supported_platform('editor') AND game_growth.supported_platform('ios')
        AND game_growth.supported_platform('windows') AND game_growth.supported_platform('macos')
        AND game_growth.supported_platform('linux') AND game_growth.supported_platform('bsd')
        AND game_growth.supported_platform('visionos');
    ASSERT NOT game_growth.supported_platform('unsupported');
END $$;

-- Until finalization, receipts acknowledge logs but analytics and attribution exclude them.
INSERT INTO public.logs(project_id, body, attributes)
VALUES (1, 'session_start', '{"telemetry.source":{"value":"gameplay"},"platform":{"value":"web"},
    "event_id":{"value":"pending"},"session_id":{"value":"pending-session"},"player_id":{"value":"pending-player"},
    "game_growth.finalized":{"value":"true"}}'),
       (1, 'progression', '{"telemetry.source":{"value":"gameplay"},"platform":{"value":"web"},
    "event_id":{"value":"legacy-result"},"session_id":{"value":"session"},"player_id":{"value":"player"},
    "status":{"value":"FAIL"},"result":{"value":"Abandoned"},"value":{"value":4}}');
DO $$ BEGIN
    ASSERT NOT EXISTS (SELECT FROM game_growth.events WHERE event_id IN ('pending', 'legacy-result'));
    ASSERT NOT EXISTS (SELECT FROM game_growth.acquisition WHERE player_id = 'pending-player');
    ASSERT (SELECT count(*) FROM game_growth.event_receipts WHERE event_id IN ('pending', 'legacy-result')) = 2;
END $$;
UPDATE public.logs SET attributes = attributes || '{"game_growth.finalized":{"type":"boolean","value":true}}'::jsonb
WHERE attributes->'event_id'->>'value' IN ('pending', 'legacy-result');
DO $$ BEGIN
    ASSERT EXISTS (SELECT FROM game_growth.events WHERE event_id = 'pending');
    ASSERT EXISTS (SELECT FROM game_growth.acquisition WHERE player_id = 'pending-player');
    ASSERT (SELECT status = 'FAIL' AND result = 'Abandoned' AND value = 4
             FROM game_growth.events WHERE project_id = 1 AND event_id = 'legacy-result');
END $$;
