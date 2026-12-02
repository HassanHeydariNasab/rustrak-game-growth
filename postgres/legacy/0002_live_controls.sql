CREATE TABLE config_revisions (
    project_id INTEGER NOT NULL,
    revision INTEGER NOT NULL,
    document TEXT NOT NULL,
    note TEXT NOT NULL,
    published_at INTEGER NOT NULL DEFAULT (unixepoch()),
    PRIMARY KEY (project_id, revision)
);

CREATE TABLE experiments (
    project_id INTEGER NOT NULL,
    experiment_key TEXT NOT NULL,
    parameter TEXT NOT NULL,
    platform TEXT NOT NULL,
    build TEXT NOT NULL,
    traffic INTEGER NOT NULL,
    control TEXT NOT NULL,
    treatment TEXT NOT NULL,
    state TEXT NOT NULL DEFAULT 'running',
    started_at INTEGER NOT NULL DEFAULT (unixepoch()),
    ended_at INTEGER,
    PRIMARY KEY (project_id, experiment_key)
);
CREATE UNIQUE INDEX experiments_open_parameter ON experiments(project_id, parameter)
    WHERE state IN ('running', 'paused');

CREATE TABLE experiment_exposures (
    project_id INTEGER NOT NULL,
    experiment_key TEXT NOT NULL,
    platform TEXT NOT NULL,
    player_id TEXT NOT NULL,
    variant TEXT NOT NULL,
    created_at INTEGER NOT NULL DEFAULT (unixepoch()),
    PRIMARY KEY (project_id, experiment_key, platform, player_id),
    FOREIGN KEY (project_id, experiment_key) REFERENCES experiments(project_id, experiment_key)
);
CREATE INDEX experiment_exposure_retention ON experiment_exposures(created_at);
