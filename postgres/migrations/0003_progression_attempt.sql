BEGIN;

ALTER TABLE gameplay
    ADD COLUMN attempt_id text,
    ADD CONSTRAINT gameplay_progression_attempt CHECK (attempt_id IS NULL OR status IS NOT NULL);

COMMIT;
