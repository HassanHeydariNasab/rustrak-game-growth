WITH RECURSIVE
scope AS (
  SELECT ?1 AS project, ?2 AS start_at, ?3 AS end_at, ?4 AS platform,
         ?5 AS currency, ?6 AS source, ?7 AS campaign, utc_today() AS today
),
days(day) AS (
  SELECT start_at FROM scope
  UNION ALL SELECT day + 86400 FROM days, scope WHERE day + 86400 < end_at
),
events AS MATERIALIZED (
  SELECT g.platform, g.player_id, g.kind, g.occurred_at, g.duration_s, g.device, g.os,
    g.browser, g.build, g.category, g.status,
    (g.attributes->'telemetry.match'->'value' = 'true'::jsonb OR g.subcategory = 'match') AS is_match
  FROM scope s JOIN gameplay g ON g.project_id = s.project
  LEFT JOIN acquisition a ON g.project_id = a.project_id AND g.platform = a.platform AND g.player_id = a.player_id
  WHERE g.occurred_at >= s.start_at AND g.occurred_at < s.end_at
    AND (s.platform IS NULL OR g.platform = s.platform)
    AND (s.source IS NULL OR (coalesce(a.source,'') = s.source AND COALESCE(a.campaign,'') = s.campaign))
),
completed_matches AS (
  SELECT platform, player_id, occurred_at
  FROM events WHERE kind = 'progression' AND status = 'COMPLETE' AND is_match
),
new_players AS MATERIALIZED (
  SELECT a.*, a.first_seen / 86400 * 86400 AS day
  FROM scope s JOIN acquisition a ON a.project_id = s.project
  WHERE a.first_seen >= s.start_at AND a.first_seen < s.end_at
    AND (s.platform IS NULL OR a.platform = s.platform)
    AND (s.source IS NULL OR (a.source = s.source AND a.campaign = s.campaign))
),
retained AS MATERIALIZED (
  SELECT n.day, n.source, n.campaign,
    CASE WHEN n.day + 86400 < s.today AND n.day + 86400 < s.end_at THEN EXISTS (
      SELECT 1 FROM gameplay g WHERE g.project_id = n.project_id
        AND g.platform = n.platform AND g.player_id = n.player_id AND g.kind = 'session_start'
        AND g.occurred_at >= n.day + 86400 AND g.occurred_at < n.day + 172800
    ) END AS d1,
    CASE WHEN n.day + 604800 < s.today AND n.day + 604800 < s.end_at THEN EXISTS (
      SELECT 1 FROM gameplay g WHERE g.project_id = n.project_id
        AND g.platform = n.platform AND g.player_id = n.player_id AND g.kind = 'session_start'
        AND g.occurred_at >= n.day + 604800 AND g.occurred_at < n.day + 691200
    ) END AS d7,
    CASE WHEN n.day + 2592000 < s.today AND n.day + 2592000 < s.end_at THEN EXISTS (
      SELECT 1 FROM gameplay g WHERE g.project_id = n.project_id
        AND g.platform = n.platform AND g.player_id = n.player_id AND g.kind = 'session_start'
        AND g.occurred_at >= n.day + 2592000 AND g.occurred_at < n.day + 2678400
    ) END AS d30
  FROM new_players n CROSS JOIN scope s
),
cohorts AS (
  SELECT day, count(*) AS players, sum(d1::integer) AS returned_d1, count(d1) AS eligible_d1,
    sum(d7::integer) AS returned_d7, count(d7) AS eligible_d7, sum(d30::integer) AS returned_d30, count(d30) AS eligible_d30
  FROM retained GROUP BY day
),
campaign_players AS (
  SELECT source, campaign, count(*) AS players, sum(d1::integer) AS returned_d1, count(d1) AS eligible_d1,
    sum(d7::integer) AS returned_d7, count(d7) AS eligible_d7
  FROM retained GROUP BY source, campaign
),
money AS (
  SELECT f.kind, f.micros, f.occurred_at, f.platform, f.player_id,
         coalesce(a.source,f.source) AS source, COALESCE(a.campaign,f.campaign) AS campaign
  FROM scope s JOIN finance f ON f.project_id = s.project
  LEFT JOIN acquisition a ON f.project_id = a.project_id AND f.platform = a.platform AND f.player_id = a.player_id
  WHERE f.currency = s.currency AND f.occurred_at >= s.start_at AND f.occurred_at < s.end_at
    AND (s.platform IS NULL OR f.platform = s.platform)
    AND (s.source IS NULL OR (coalesce(a.source,f.source) = s.source AND COALESCE(a.campaign,f.campaign) = s.campaign))
),
campaign_money AS (
  SELECT source, campaign,
    sum(CASE kind WHEN 'purchase' THEN micros WHEN 'ad_revenue' THEN micros WHEN 'refund' THEN -micros ELSE 0 END) AS net,
    sum(CASE WHEN kind = 'spend' THEN micros ELSE 0 END) AS spend,
    count(*) FILTER (WHERE kind = 'spend') AS spend_records
  FROM money GROUP BY source, campaign
),
campaign_keys AS (
  SELECT source, campaign FROM campaign_players UNION SELECT source, campaign FROM campaign_money
),
active_by_day AS (
  SELECT platform, player_id, occurred_at / 86400 * 86400 AS day, count(*) AS sessions
  FROM events WHERE kind = 'session_start' GROUP BY platform, player_id, day
),
daily AS (
  SELECT day, count(*) AS active, sum(sessions) AS sessions
  FROM active_by_day GROUP BY day
),
tutorial_started AS (
  SELECT e.platform, e.player_id, min(e.occurred_at) AS time
  FROM events e JOIN new_players n USING(platform, player_id)
  WHERE e.kind = 'tutorial_start' AND e.occurred_at >= n.first_seen GROUP BY e.platform, e.player_id
),
tutorial_finished AS (
  SELECT e.platform, e.player_id, min(e.occurred_at) AS time
  FROM events e JOIN tutorial_started p USING(platform, player_id)
  WHERE e.kind = 'tutorial_complete' AND e.occurred_at >= p.time GROUP BY e.platform, e.player_id
),
first_match AS (
  SELECT e.platform, e.player_id
  FROM completed_matches e JOIN tutorial_finished p USING(platform, player_id)
  WHERE e.occurred_at >= p.time GROUP BY e.platform, e.player_id
)
SELECT json_build_object(
  'today', (SELECT today FROM scope),
  'active', (SELECT count(*) FROM (SELECT platform, player_id FROM active_by_day GROUP BY platform, player_id)),
  'new_players', (SELECT count(*) FROM new_players),
  'sessions', (SELECT count(*) FROM events WHERE kind = 'session_start'),
  'ended_sessions', (SELECT count(*) FROM events WHERE kind = 'session_end'),
  'play_seconds', (SELECT coalesce(sum(duration_s),0) FROM events WHERE kind = 'session_end'),
  'match_players', (SELECT count(*) FROM (SELECT platform, player_id FROM completed_matches GROUP BY platform, player_id)),
  'matches', (SELECT count(*) FROM completed_matches),
  'd1', (SELECT avg(d1::integer) FROM retained),
  'd7', (SELECT avg(d7::integer) FROM retained),
  'd30', (SELECT avg(d30::integer) FROM retained),
  'first_match_players', (SELECT count(*) FROM (
    SELECT e.platform,e.player_id FROM completed_matches e JOIN new_players n USING(platform,player_id)
    WHERE e.occurred_at >= n.first_seen GROUP BY e.platform,e.player_id
  )),
  'funnel', json_build_array(
    (SELECT count(*) FROM new_players), (SELECT count(*) FROM tutorial_started),
    (SELECT count(*) FROM tutorial_finished), (SELECT count(*) FROM first_match)
  ),
  'trend', coalesce((SELECT json_agg(json_build_object(
    'day', to_char(to_timestamp(day) AT TIME ZONE 'UTC', 'YYYY-MM-DD'), 'active', coalesce(active,0), 'sessions', coalesce(sessions,0),
    'new_players', coalesce(players,0)
  ) ORDER BY day) FROM days LEFT JOIN daily USING(day) LEFT JOIN cohorts USING(day)), '[]'::json),
  'cohorts', coalesce((SELECT json_agg(json_build_object(
    'day',to_char(to_timestamp(day) AT TIME ZONE 'UTC', 'YYYY-MM-DD'),'players',players,
    'd1',1.0*returned_d1/nullif(eligible_d1,0),'d7',1.0*returned_d7/nullif(eligible_d7,0),
    'd30',1.0*returned_d30/nullif(eligible_d30,0)
  ) ORDER BY day DESC) FROM cohorts), '[]'::json),
  'campaigns', coalesce((SELECT json_agg(json_build_object(
    'source',source,'campaign',campaign,'players',players,'d1',d1,'d7',d7,'net',net,'spend',spend
  )) FROM (
    SELECT k.source,k.campaign,coalesce(p.players,0) AS players,1.0*p.returned_d1/nullif(p.eligible_d1,0) AS d1,
      1.0*p.returned_d7/nullif(p.eligible_d7,0) AS d7,coalesce(m.net,0) AS net,
      CASE WHEN m.spend_records > 0 THEN m.spend END AS spend
    FROM campaign_keys k LEFT JOIN campaign_players p USING(source,campaign) LEFT JOIN campaign_money m USING(source,campaign)
    ORDER BY players DESC, net DESC, k.source, k.campaign LIMIT 100
  )), '[]'::json),
  'devices', coalesce((SELECT json_agg(json_build_object(
    'platform',platform,'device',device,'os',os,'browser',browser,'build',build,'players',players,'sessions',sessions
  )) FROM (
    SELECT platform,device,os,browser,build,count(DISTINCT player_id) AS players,count(*) AS sessions
    FROM events WHERE kind = 'session_start' GROUP BY platform,device,os,browser,build
    ORDER BY players DESC, sessions DESC, platform, device, os, browser, build LIMIT 50
  )), '[]'::json),
  'levels', coalesce((SELECT json_agg(json_build_object(
    'level',level,'started',started,'completed',completed,'failed',failed
  )) FROM (
    SELECT category AS level, count(*) FILTER (WHERE status = 'START') AS started,
      count(*) FILTER (WHERE status = 'COMPLETE') AS completed, count(*) FILTER (WHERE status = 'FAIL') AS failed
    FROM events WHERE kind = 'progression' AND category <> '' AND status IS NOT NULL
    GROUP BY category ORDER BY started DESC, category LIMIT 50
  )), '[]'::json),
  'finance', (SELECT json_build_object(
    'purchases',coalesce(sum(micros) FILTER (WHERE kind='purchase'),0),
    'ads',coalesce(sum(micros) FILTER (WHERE kind='ad_revenue'),0),
    'refunds',coalesce(sum(micros) FILTER (WHERE kind='refund'),0),
    'spend',sum(micros) FILTER (WHERE kind='spend'),
    'paying_players',(SELECT count(*) FROM (SELECT platform,player_id FROM money WHERE kind='purchase' AND player_id<>'' GROUP BY platform,player_id)),
    'purchase_records',count(*) FILTER (WHERE kind='purchase'),
    'records',count(*)
  ) FROM money)
)::text AS report;
