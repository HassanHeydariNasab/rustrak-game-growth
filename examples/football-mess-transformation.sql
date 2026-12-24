WITH original AS (
    SELECT kind, attributes,
        attributes->'status'->>'value' AS status,
        attributes->'category'->>'value' AS category,
        attributes->'result'->>'value' AS result
    FROM event
), outcome AS (
    SELECT *,
        CASE
            WHEN result IN ('ABANDONED', 'Abandoned') THEN 'ABANDONED'
            WHEN category LIKE 'challenge-pack-%' AND status = 'COMPLETE' THEN 'CHALLENGE_PASS'
            WHEN category LIKE 'challenge-pack-%' AND status = 'FAIL' THEN 'CHALLENGE_FAIL'
            WHEN result = 'Left side win' AND category = 'player vs bot' THEN 'BOT_WINS'
            WHEN result = 'Right side win' AND category = 'player vs bot' THEN 'PLAYER_WINS'
            WHEN result = 'Left side win' THEN 'LEFT_WINS'
            WHEN result = 'Right side win' THEN 'RIGHT_WINS'
            WHEN result = 'Draw' THEN 'DRAW'
            ELSE coalesce(result, CASE status WHEN 'COMPLETE' THEN 'LEVEL_PASS' ELSE 'LEVEL_FAIL' END)
        END AS normalized_result
    FROM original
)
SELECT CASE
    WHEN kind = 'progression' AND status IN ('COMPLETE', 'FAIL') THEN
        (CASE WHEN category IN ('player vs player', 'player vs bot') THEN attributes - 'value' ELSE attributes END)
        || jsonb_build_object(
            'status', '{"type":"string","value":"END"}'::jsonb,
            'result', jsonb_build_object('type', 'string', 'value', normalized_result))
    WHEN kind = 'progression' AND status = 'END' AND category LIKE 'challenge-pack-%'
        AND attributes ? 'left_score' THEN
        (attributes - 'left_score' - 'right_score')
        || jsonb_build_object('value', coalesce(attributes->'value', attributes->'left_score'))
    WHEN kind = 'earn' OR kind = 'expense' THEN
        (attributes - 'category' - 'subcategory')
        || CASE WHEN attributes ? 'category' AND NOT (attributes ? 'reason')
            THEN jsonb_build_object('reason', attributes->'category') ELSE '{}'::jsonb END
        || CASE WHEN attributes ? 'subcategory' AND NOT (attributes ? 'item')
            THEN jsonb_build_object('item', attributes->'subcategory') ELSE '{}'::jsonb END
    ELSE attributes
END AS attributes
FROM outcome;
