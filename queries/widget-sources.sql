WITH events AS (
    SELECT * FROM game_growth.widget_events
), gameplay AS (
    SELECT g.*, a.first_seen
    FROM game_growth.widget_gameplay g
    LEFT JOIN game_growth.widget_players a USING (platform, player_id)
)
