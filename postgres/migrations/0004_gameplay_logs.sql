BEGIN;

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

COMMIT;
