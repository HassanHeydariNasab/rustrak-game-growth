BEGIN;

ALTER TABLE gameplay
    ADD COLUMN status text,
    ADD COLUMN value numeric,
    ADD COLUMN result text,
    ADD COLUMN category text,
    ADD COLUMN subcategory text,
    ADD CONSTRAINT gameplay_progression_fields CHECK (
        (status IS NULL AND value IS NULL AND result IS NULL AND category IS NULL
            AND subcategory IS NULL AND kind <> 'progression')
        OR (status IS NOT NULL AND category IS NOT NULL AND btrim(category) <> ''
            AND ((kind = 'progression' AND status IN ('START', 'FAIL', 'COMPLETE'))
                 OR (kind = 'match_complete' AND status = 'COMPLETE')))
    );

COMMIT;
