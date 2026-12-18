export const displays = { table: 'Table', line: 'Line chart', bar: 'Bar chart', metric: 'Single number' } as const;
export type SqlDraft = { title: string; sql: string; display: keyof typeof displays };
export type SqlWidget = SqlDraft & { id: string };

const recentEvents = "occurred_at >= now() - INTERVAL '30 days'";

function playersOverTime(interval: 'day' | 'hour') {
  return `WITH player_starts AS (
  SELECT date_trunc('${interval}', occurred_at, time_zone) AS period,
    time_zone, platform, player_id, min(first_seen) AS first_seen
  FROM events
  CROSS JOIN (SELECT 'UTC' AS time_zone) AS settings
  WHERE event_source = 'gameplay' AND kind = 'session_start' AND ${recentEvents}
  GROUP BY 1, 2, 3, 4
)
SELECT ${interval === 'day' ? '(period AT TIME ZONE time_zone)::date AS period' : 'period'}, count(*) AS active_players,
  count(*) FILTER (WHERE first_seen >= period) AS new_players,
  count(*) FILTER (WHERE first_seen < period) AS returning_players
FROM player_starts
GROUP BY player_starts.period, time_zone
ORDER BY period`;
}

export const sqlPresets = {
  custom: {
    title: 'Custom SQL', display: 'table',
    sql: `SELECT kind, occurred_at, platform, language, os
FROM events
WHERE ${recentEvents}
ORDER BY occurred_at DESC
LIMIT 100`,
  },
  landingViews: {
    title: 'Landing views', display: 'metric',
    sql: `SELECT count(*) AS views
FROM events
WHERE event_source = 'landing' AND kind = 'landing_view'
  AND ${recentEvents}`,
  },
  downloads: {
    title: 'Android download clicks', display: 'metric',
    sql: `SELECT count(*) AS download_clicks
FROM events
WHERE event_source = 'landing' AND kind = 'android_download_click'
  AND ${recentEvents}`,
  },
  landingActivity: {
    title: 'Landing activity by day', display: 'line',
    sql: `SELECT (occurred_at AT TIME ZONE 'UTC')::date AS day,
  count(*) FILTER (WHERE kind = 'landing_view') AS views,
  count(*) FILTER (WHERE kind = 'web_play_click') AS play_clicks,
  count(*) FILTER (WHERE kind = 'android_download_click') AS download_clicks
FROM events
WHERE event_source = 'landing' AND ${recentEvents}
GROUP BY 1
ORDER BY 1`,
  },
  landingDevices: {
    title: 'Landing visitors by OS and language', display: 'table',
    sql: `SELECT coalesce(os, 'Unknown') AS os,
  coalesce(language, 'Unknown') AS language,
  count(DISTINCT session_id) AS visits
FROM events
WHERE event_source = 'landing' AND kind = 'landing_view'
  AND ${recentEvents}
GROUP BY 1, 2
ORDER BY visits DESC
LIMIT 50`,
  },
  campaigns: {
    title: 'Landing campaigns', display: 'table',
    sql: `SELECT coalesce(source, 'Direct') AS source,
  coalesce(campaign, 'None') AS campaign,
  count(*) FILTER (WHERE kind = 'landing_view') AS views,
  count(*) FILTER (WHERE kind = 'web_play_click') AS play_clicks,
  count(*) FILTER (WHERE kind = 'android_download_click') AS download_clicks
FROM events
WHERE event_source = 'landing' AND ${recentEvents}
GROUP BY 1, 2
ORDER BY views DESC
LIMIT 50`,
  },
  activePlayers: {
    title: 'Active, new and returning players by day', display: 'line',
    sql: playersOverTime('day'),
  },
  hourlyPlayers: {
    title: 'Active, new and returning players by hour', display: 'line',
    sql: playersOverTime('hour'),
  },
  playerTotals: {
    title: 'Active, new and returning player totals', display: 'table',
    sql: `WITH date_range AS (
  SELECT now() - INTERVAL '30 days' AS start_at
), player_starts AS (
  SELECT platform, player_id, min(first_seen) AS first_seen
  FROM events
  WHERE event_source = 'gameplay' AND kind = 'session_start'
    AND occurred_at >= (SELECT start_at FROM date_range)
  GROUP BY 1, 2
)
SELECT count(*) AS active_players,
  count(*) FILTER (WHERE first_seen >= start_at) AS new_players,
  count(*) FILTER (WHERE first_seen < start_at) AS returning_players
FROM player_starts CROSS JOIN date_range`,
  },
  sessions: {
    title: 'Sessions by day', display: 'line',
    sql: `SELECT (occurred_at AT TIME ZONE 'UTC')::date AS day,
  count(*) AS sessions
FROM events
WHERE event_source = 'gameplay' AND kind = 'session_start' AND ${recentEvents}
GROUP BY 1
ORDER BY 1`,
  },
  totalPlaytime: {
    title: 'Total playtime in seconds', display: 'metric',
    sql: `SELECT coalesce(sum(duration_s), 0) AS play_seconds
FROM events
WHERE event_source = 'gameplay' AND kind = 'session_end' AND ${recentEvents}`,
  },
  playtimeByDay: {
    title: 'Playtime by day', display: 'line',
    sql: `SELECT (occurred_at AT TIME ZONE 'UTC')::date AS day, sum(duration_s) AS play_seconds
FROM events
WHERE event_source = 'gameplay' AND kind = 'session_end' AND ${recentEvents}
GROUP BY 1
ORDER BY 1`,
  },
  playerActivity: {
    title: 'Player activity', display: 'table',
    sql: `WITH date_range AS (
  SELECT now() - INTERVAL '30 days' AS start_at
), activity AS (
  SELECT player_id, platform, count(*) FILTER (WHERE kind = 'session_start') AS sessions,
    coalesce(sum(duration_s) FILTER (WHERE kind = 'session_end'), 0) AS play_seconds,
    min(first_seen) AS first_seen
  FROM events
  WHERE event_source = 'gameplay' AND kind IN ('session_start', 'session_end')
    AND occurred_at >= (SELECT start_at FROM date_range)
  GROUP BY 1, 2
), latest AS (
  SELECT DISTINCT ON (player_id, platform) player_id, platform, device, country, language, os, browser, build
  FROM events
  WHERE event_source = 'gameplay' AND kind = 'session_start'
    AND occurred_at >= (SELECT start_at FROM date_range)
  ORDER BY player_id, platform, occurred_at DESC, event_id DESC
)
SELECT player_id, platform, sessions, play_seconds, first_seen,
  device, country, language, os, browser, build
FROM activity
LEFT JOIN latest USING (player_id, platform)
ORDER BY sessions DESC, player_id, platform`,
  },
  playerDevices: {
    title: 'Active players by device, country and language', display: 'table',
    sql: `WITH latest AS (
  SELECT DISTINCT ON (player_id, platform) player_id, platform, device, country, language
  FROM events
  WHERE event_source = 'gameplay' AND kind = 'session_start' AND ${recentEvents}
  ORDER BY player_id, platform, occurred_at DESC, event_id DESC
)
SELECT coalesce(nullif(device, ''), 'Unknown') AS device,
  coalesce(nullif(country, ''), 'Unknown') AS country,
  coalesce(nullif(language, ''), 'Unknown') AS language,
  count(*) AS active_players
FROM latest
GROUP BY 1, 2, 3
ORDER BY active_players DESC, device, country, language`,
  },
  matchOutcomes: {
    title: 'Match attempts by category', display: 'bar',
    sql: `SELECT coalesce(category, 'Unspecified') AS category,
  count(DISTINCT attempt_id) FILTER (WHERE status = 'START') AS started,
  count(DISTINCT attempt_id) FILTER (WHERE status = 'COMPLETE') AS completed,
  count(DISTINCT attempt_id) FILTER (WHERE status = 'FAIL') AS abandoned
FROM events
WHERE event_source = 'gameplay' AND kind = 'progression'
  AND (attributes->'telemetry.match'->'value' = 'true'::jsonb)
  AND ${recentEvents}
GROUP BY 1
ORDER BY started DESC
LIMIT 20`,
  },
  playtime: {
    title: 'Average playtime by platform', display: 'bar',
    sql: `SELECT platform, round(avg(duration_s), 1) AS average_seconds
FROM events
WHERE event_source = 'gameplay' AND kind = 'session_end' AND ${recentEvents}
GROUP BY 1
ORDER BY 1`,
  },
} satisfies Record<string, SqlDraft>;

export const sqlStarterWidgets: SqlWidget[] = (
  ['landingViews', 'downloads', 'landingActivity', 'activePlayers'] as const
).map(id => ({ ...sqlPresets[id], id }));
