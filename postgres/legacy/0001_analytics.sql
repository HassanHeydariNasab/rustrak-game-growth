CREATE TABLE gameplay (
    project_id INTEGER NOT NULL,
    event_id TEXT NOT NULL,
    platform TEXT NOT NULL,
    player_id TEXT NOT NULL,
    session_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    occurred_at INTEGER NOT NULL,
    created_at INTEGER NOT NULL DEFAULT (unixepoch()),
    source TEXT NOT NULL,
    campaign TEXT NOT NULL,
    build TEXT NOT NULL,
    device TEXT NOT NULL,
    os TEXT NOT NULL,
    browser TEXT NOT NULL,
    level TEXT NOT NULL,
    duration_s INTEGER NOT NULL,
    PRIMARY KEY (project_id, event_id)
);
CREATE INDEX gameplay_window ON gameplay(project_id, occurred_at);
CREATE INDEX gameplay_retention ON gameplay(created_at);
CREATE INDEX gameplay_player_kind ON gameplay(project_id, platform, player_id, kind, occurred_at);
CREATE UNIQUE INDEX gameplay_session_markers ON gameplay(project_id, platform, player_id, session_id, kind)
    WHERE kind IN ('session_start', 'session_end');

-- Keep first touch when old gameplay events expire.
CREATE TABLE acquisition (
    project_id INTEGER NOT NULL,
    platform TEXT NOT NULL,
    player_id TEXT NOT NULL,
    first_seen INTEGER NOT NULL,
    first_event_id TEXT NOT NULL,
    source TEXT NOT NULL,
    campaign TEXT NOT NULL,
    PRIMARY KEY (project_id, platform, player_id)
);
CREATE INDEX acquisition_window ON acquisition(project_id, first_seen);
CREATE TRIGGER gameplay_first_session AFTER INSERT ON gameplay WHEN NEW.kind = 'session_start'
BEGIN
    INSERT INTO acquisition VALUES (
        NEW.project_id, NEW.platform, NEW.player_id, NEW.occurred_at,
        NEW.event_id, NEW.source, NEW.campaign
    )
    ON CONFLICT(project_id, platform, player_id) DO UPDATE SET
        first_seen = excluded.first_seen, first_event_id = excluded.first_event_id,
        source = excluded.source, campaign = excluded.campaign
    WHERE (excluded.first_seen, excluded.first_event_id) < (acquisition.first_seen, acquisition.first_event_id);
END;

CREATE TABLE finance (
    project_id INTEGER NOT NULL,
    record_id TEXT NOT NULL,
    platform TEXT NOT NULL,
    player_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    occurred_at INTEGER NOT NULL,
    created_at INTEGER NOT NULL DEFAULT (unixepoch()),
    source TEXT NOT NULL,
    campaign TEXT NOT NULL,
    currency TEXT NOT NULL,
    micros INTEGER NOT NULL,
    PRIMARY KEY (project_id, record_id)
);
CREATE INDEX finance_window ON finance(project_id, currency, occurred_at);
CREATE INDEX finance_retention ON finance(created_at);
