BEGIN;

-- The API stores event times as Unix seconds and truncates positive epoch values
-- to UTC buckets. Use floor so a database clock never rounds up into a bucket.
CREATE FUNCTION unixepoch() RETURNS bigint LANGUAGE sql STABLE AS $$
    SELECT floor(extract(epoch FROM statement_timestamp()))::bigint
$$;
CREATE FUNCTION utc_today() RETURNS bigint LANGUAGE sql STABLE AS $$
    SELECT unixepoch() / 86400 * 86400
$$;

CREATE TABLE gameplay (
    project_id bigint NOT NULL,
    event_id text NOT NULL,
    platform text NOT NULL,
    player_id text NOT NULL,
    session_id text NOT NULL,
    kind text NOT NULL,
    occurred_at bigint NOT NULL,
    created_at bigint NOT NULL DEFAULT unixepoch(),
    source text NOT NULL,
    campaign text NOT NULL,
    build text NOT NULL,
    device text NOT NULL,
    os text NOT NULL,
    browser text NOT NULL,
    level text NOT NULL,
    duration_s bigint NOT NULL,
    country text NOT NULL DEFAULT '',
    language text NOT NULL DEFAULT '',
    status text,
    value numeric,
    result text,
    category text,
    subcategory text,
    ip_address inet,
    attempt_id text,
    CONSTRAINT gameplay_progression_ip CHECK (ip_address IS NULL OR status IS NOT NULL),
    CONSTRAINT gameplay_progression_attempt CHECK (attempt_id IS NULL OR status IS NOT NULL),
    CONSTRAINT gameplay_progression_fields CHECK (
        (status IS NULL AND value IS NULL AND result IS NULL AND category IS NULL
            AND subcategory IS NULL AND kind <> 'progression')
        OR (status IS NOT NULL AND category IS NOT NULL AND btrim(category) <> ''
            AND ((kind = 'progression' AND status IN ('START', 'FAIL', 'COMPLETE'))
                 OR (kind = 'match_complete' AND status = 'COMPLETE')))
    ),
    PRIMARY KEY (project_id, event_id)
);
CREATE INDEX gameplay_window ON gameplay(project_id, occurred_at, event_id);
CREATE INDEX gameplay_retention ON gameplay(created_at);
CREATE INDEX gameplay_player_kind ON gameplay(project_id, platform, player_id, kind, occurred_at);
CREATE UNIQUE INDEX gameplay_session_markers ON gameplay(project_id, platform, player_id, session_id, kind)
    WHERE kind IN ('session_start', 'session_end');

CREATE TABLE gameplay_log_outbox (
    project_id bigint NOT NULL,
    event_id text NOT NULL,
    sentry_key uuid NOT NULL,
    payload jsonb NOT NULL,
    next_attempt_at timestamptz NOT NULL DEFAULT now(),
    attempts integer NOT NULL DEFAULT 0,
    PRIMARY KEY (project_id, event_id)
);
CREATE INDEX gameplay_log_outbox_pending ON gameplay_log_outbox(next_attempt_at);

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

CREATE FUNCTION track_first_session() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO acquisition (project_id, platform, player_id, first_seen, first_event_id, source, campaign)
    VALUES (NEW.project_id, NEW.platform, NEW.player_id, NEW.occurred_at, NEW.event_id, NEW.source, NEW.campaign)
    ON CONFLICT (project_id, platform, player_id) DO UPDATE SET
        first_seen = excluded.first_seen, first_event_id = excluded.first_event_id,
        source = excluded.source, campaign = excluded.campaign
    WHERE (excluded.first_seen, excluded.first_event_id) < (acquisition.first_seen, acquisition.first_event_id);
    RETURN NULL;
END;
$$;
CREATE TRIGGER gameplay_first_session AFTER INSERT ON gameplay
    FOR EACH ROW WHEN (NEW.kind = 'session_start') EXECUTE FUNCTION track_first_session();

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

COMMIT;
