WITH participants AS MATERIALIZED (
    SELECT x.*, x.created_at / 86400 * 86400 AS day,
           unixepoch() >= x.created_at + 86400 AS match_mature,
           x.created_at / 86400 * 86400 + 172800 <= unixepoch() AS d1_mature
    FROM experiment_exposures x WHERE x.project_id = ?1
),
outcomes AS (
    SELECT p.experiment_key, p.variant, p.match_mature, p.d1_mature,
      EXISTS (
        SELECT 1 FROM events g
        WHERE g.project_id = p.project_id AND g.platform = p.platform AND g.player_id = p.player_id
          AND g.event_source = 'gameplay' AND g.kind = 'progression' AND g.status = 'COMPLETE'
          AND (g.attributes->'telemetry.match'->'value' = 'true'::jsonb)
          AND g.occurred_at >= to_timestamp(p.created_at) AND g.occurred_at < to_timestamp(p.created_at + 86400)
      ) AS observed,
      CASE WHEN p.d1_mature THEN EXISTS (
        SELECT 1 FROM events g
        WHERE g.project_id = p.project_id AND g.platform = p.platform AND g.player_id = p.player_id
          AND g.event_source = 'gameplay' AND g.kind = 'session_start' AND g.occurred_at >= to_timestamp(p.day + 86400) AND g.occurred_at < to_timestamp(p.day + 172800)
      ) END AS returned
    FROM participants p
)
SELECT experiment_key, variant, count(*) AS exposed, sum(observed::integer) AS observed,
       sum(match_mature::integer) AS match_eligible, coalesce(sum(observed::integer) FILTER (WHERE match_mature),0) AS completed, sum(d1_mature::integer) AS d1_eligible,
       coalesce(sum(returned::integer),0) AS returned
FROM outcomes GROUP BY experiment_key, variant
