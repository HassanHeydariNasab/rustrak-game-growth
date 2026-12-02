ALTER TABLE gameplay ADD COLUMN country TEXT NOT NULL DEFAULT '';
ALTER TABLE gameplay ADD COLUMN language TEXT NOT NULL DEFAULT '';

DROP INDEX gameplay_window;
CREATE INDEX gameplay_window ON gameplay(project_id, occurred_at, event_id);
