-- Data repair is intentionally irreversible. Before restoring the V15 unique
-- index (which includes merged rows), clear person_external_id on any merged
-- row that collides with an active row or an earlier merged row in the same
-- workspace so rollback succeeds even if an active visitor claimed an ID left
-- on a dangling or cyclic merged row under V16.
LOCK TABLE $SCHEMA$.ga_visitors IN ACCESS EXCLUSIVE MODE;

--SPLIT--

WITH ranked AS (
  SELECT id,
         ROW_NUMBER() OVER (
           PARTITION BY workspace_id, person_external_id
           ORDER BY (status = 'merged'), first_seen_at ASC, id ASC
         ) AS rn
  FROM $SCHEMA$.ga_visitors
  WHERE person_external_id IS NOT NULL
)
UPDATE $SCHEMA$.ga_visitors visitor
SET person_external_id = NULL,
    updated_at = CURRENT_TIMESTAMP
FROM ranked
WHERE visitor.id = ranked.id
  AND visitor.status = 'merged'
  AND ranked.rn > 1;

--SPLIT--

DROP INDEX IF EXISTS $SCHEMA$.idx_ga_visitors_person_external_id;

--SPLIT--

CREATE UNIQUE INDEX idx_ga_visitors_person_external_id
  ON $SCHEMA$.ga_visitors (workspace_id, person_external_id)
  WHERE person_external_id IS NOT NULL;
