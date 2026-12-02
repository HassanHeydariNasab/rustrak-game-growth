BEGIN;

ALTER TABLE gameplay
    ADD COLUMN ip_address inet,
    ADD CONSTRAINT gameplay_progression_ip CHECK (ip_address IS NULL OR status IS NOT NULL);

COMMIT;
