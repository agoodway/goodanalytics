-- Data repair is intentionally irreversible. Restoring the V15 unique index
-- re-includes merged rows.
DROP INDEX IF EXISTS $SCHEMA$.idx_ga_visitors_person_external_id;

--SPLIT--

CREATE UNIQUE INDEX idx_ga_visitors_person_external_id
  ON $SCHEMA$.ga_visitors (workspace_id, person_external_id)
  WHERE person_external_id IS NOT NULL;
