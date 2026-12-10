-- Narrow idx_ga_visitors_person_external_id to active (non-merged) visitors and
-- repair pre-V16 merges where a merged row retained person identity that its
-- surviving visitor lacked.
--
-- Acquire ACCESS EXCLUSIVE upfront so the index swap and repair run without a
-- lock-upgrade deadlock. Keep this migration inside its default transaction.
LOCK TABLE $SCHEMA$.ga_visitors IN ACCESS EXCLUSIVE MODE;

--SPLIT--

DROP INDEX IF EXISTS $SCHEMA$.idx_ga_visitors_person_external_id;

--SPLIT--

CREATE UNIQUE INDEX idx_ga_visitors_person_external_id
  ON $SCHEMA$.ga_visitors (workspace_id, person_external_id)
  WHERE person_external_id IS NOT NULL AND status <> 'merged';

--SPLIT--

WITH RECURSIVE families(survivor_id, workspace_id, member_id) AS (
  SELECT survivor.id, survivor.workspace_id, survivor.id
  FROM $SCHEMA$.ga_visitors survivor
  WHERE survivor.status <> 'merged'
    AND (
      survivor.first_seen_at IS DISTINCT FROM TIMESTAMPTZ '1970-01-01 00:00:00+00'
      OR survivor.last_seen_at IS DISTINCT FROM TIMESTAMPTZ '1970-01-01 00:00:00+00'
    )
    AND EXISTS (
      SELECT 1 FROM $SCHEMA$.ga_visitors child
      WHERE child.merged_into_id = survivor.id
        AND child.workspace_id = survivor.workspace_id
        AND child.status = 'merged'
    )
  UNION
  SELECT family.survivor_id, family.workspace_id, child.id
  FROM families family
  JOIN $SCHEMA$.ga_visitors child
    ON child.merged_into_id = family.member_id
   AND child.workspace_id = family.workspace_id
   AND child.status = 'merged'
), members AS MATERIALIZED (
  SELECT family.survivor_id,
         family.workspace_id,
         family.member_id,
         survivor.first_seen_at AS survivor_first_seen_at,
         survivor.person_external_id AS survivor_person_external_id,
         visitor.first_seen_at,
         visitor.person_external_id,
         visitor.person_email,
         visitor.person_phone,
         visitor.person_name,
         visitor.person_metadata,
         visitor.identified_at
  FROM families family
  JOIN $SCHEMA$.ga_visitors survivor ON survivor.id = family.survivor_id
  JOIN $SCHEMA$.ga_visitors visitor ON visitor.id = family.member_id
), candidate_external_ids AS (
  SELECT DISTINCT ON (m.survivor_id, m.workspace_id)
         m.survivor_id,
         m.workspace_id,
         m.survivor_first_seen_at,
         m.person_external_id
  FROM members m
  WHERE m.member_id <> m.survivor_id
    AND m.survivor_person_external_id IS NULL
    AND m.person_external_id IS NOT NULL
    AND NOT EXISTS (
      SELECT 1
      FROM $SCHEMA$.ga_visitors active
      WHERE active.workspace_id = m.workspace_id
        AND active.status <> 'merged'
        AND active.person_external_id = m.person_external_id
    )
  ORDER BY m.survivor_id, m.workspace_id, m.first_seen_at ASC, m.member_id ASC
), recovered_external_id AS (
  SELECT DISTINCT ON (workspace_id, person_external_id)
         survivor_id, workspace_id, person_external_id
  FROM candidate_external_ids
  ORDER BY workspace_id, person_external_id, survivor_first_seen_at ASC, survivor_id ASC
), recovered_email AS (
  SELECT DISTINCT ON (survivor_id, workspace_id)
         survivor_id, workspace_id, person_email
  FROM members
  WHERE person_email IS NOT NULL
  ORDER BY survivor_id, workspace_id, (member_id <> survivor_id), first_seen_at ASC, member_id ASC
), recovered_phone AS (
  SELECT DISTINCT ON (survivor_id, workspace_id)
         survivor_id, workspace_id, person_phone
  FROM members
  WHERE person_phone IS NOT NULL
  ORDER BY survivor_id, workspace_id, (member_id <> survivor_id), first_seen_at ASC, member_id ASC
), recovered_name AS (
  SELECT DISTINCT ON (survivor_id, workspace_id)
         survivor_id, workspace_id, person_name
  FROM members
  WHERE person_name IS NOT NULL
  ORDER BY survivor_id, workspace_id, (member_id <> survivor_id), first_seen_at ASC, member_id ASC
), metadata_entries AS (
  SELECT DISTINCT ON (m.survivor_id, m.workspace_id, kv.key)
         m.survivor_id,
         m.workspace_id,
         kv.key,
         kv.value
  FROM members m
  CROSS JOIN LATERAL jsonb_each(
    CASE
      WHEN jsonb_typeof(m.person_metadata) = 'object' THEN m.person_metadata
      ELSE '{}'::jsonb
    END
  ) AS kv(key, value)
  ORDER BY m.survivor_id, m.workspace_id, kv.key,
           (m.member_id <> m.survivor_id), m.first_seen_at ASC, m.member_id ASC
), recovered_metadata AS (
  SELECT survivor_id, workspace_id, jsonb_object_agg(key, value) AS person_metadata
  FROM metadata_entries
  GROUP BY survivor_id, workspace_id
), recovered_identified_at AS (
  SELECT survivor_id, workspace_id, MIN(identified_at) AS identified_at
  FROM members
  WHERE identified_at IS NOT NULL
  GROUP BY survivor_id, workspace_id
), recovered AS (
  SELECT survivor.id AS survivor_id,
         survivor.workspace_id,
         COALESCE(survivor.person_external_id, ext.person_external_id) AS person_external_id,
         COALESCE(survivor.person_email, email.person_email) AS person_email,
         COALESCE(survivor.person_phone, phone.person_phone) AS person_phone,
         COALESCE(survivor.person_name, name.person_name) AS person_name,
         COALESCE(meta.person_metadata, '{}'::jsonb) AS person_metadata,
         identified.identified_at,
         CASE
           WHEN survivor.status = 'anonymous'
             AND (
               (survivor.person_external_id IS NULL AND ext.person_external_id IS NOT NULL)
               OR (survivor.person_email IS NULL AND email.person_email IS NOT NULL)
               OR (survivor.identified_at IS NULL AND identified.identified_at IS NOT NULL)
             )
           THEN 'identified'
           ELSE survivor.status
         END AS status
  FROM (SELECT DISTINCT survivor_id, workspace_id FROM families) target
  JOIN $SCHEMA$.ga_visitors survivor
    ON survivor.id = target.survivor_id
   AND survivor.workspace_id = target.workspace_id
  LEFT JOIN recovered_external_id ext
    ON ext.survivor_id = target.survivor_id AND ext.workspace_id = target.workspace_id
  LEFT JOIN recovered_email email
    ON email.survivor_id = target.survivor_id AND email.workspace_id = target.workspace_id
  LEFT JOIN recovered_phone phone
    ON phone.survivor_id = target.survivor_id AND phone.workspace_id = target.workspace_id
  LEFT JOIN recovered_name name
    ON name.survivor_id = target.survivor_id AND name.workspace_id = target.workspace_id
  LEFT JOIN recovered_metadata meta
    ON meta.survivor_id = target.survivor_id AND meta.workspace_id = target.workspace_id
  LEFT JOIN recovered_identified_at identified
    ON identified.survivor_id = target.survivor_id AND identified.workspace_id = target.workspace_id
)
UPDATE $SCHEMA$.ga_visitors survivor
SET person_external_id = recovered.person_external_id,
    person_email = recovered.person_email,
    person_phone = recovered.person_phone,
    person_name = recovered.person_name,
    person_metadata = recovered.person_metadata,
    identified_at = recovered.identified_at,
    status = recovered.status,
    updated_at = CURRENT_TIMESTAMP
FROM recovered
WHERE survivor.id = recovered.survivor_id
  AND survivor.workspace_id = recovered.workspace_id
  AND (
    survivor.person_external_id,
    survivor.person_email,
    survivor.person_phone,
    survivor.person_name,
    survivor.person_metadata,
    survivor.identified_at,
    survivor.status
  ) IS DISTINCT FROM (
    recovered.person_external_id,
    recovered.person_email,
    recovered.person_phone,
    recovered.person_name,
    recovered.person_metadata,
    recovered.identified_at,
    recovered.status
  );

--SPLIT--

WITH RECURSIVE families(survivor_id, workspace_id, member_id) AS (
  SELECT survivor.id, survivor.workspace_id, survivor.id
  FROM $SCHEMA$.ga_visitors survivor
  WHERE survivor.status <> 'merged'
    AND (
      survivor.first_seen_at IS DISTINCT FROM TIMESTAMPTZ '1970-01-01 00:00:00+00'
      OR survivor.last_seen_at IS DISTINCT FROM TIMESTAMPTZ '1970-01-01 00:00:00+00'
    )
    AND EXISTS (
      SELECT 1 FROM $SCHEMA$.ga_visitors child
      WHERE child.merged_into_id = survivor.id
        AND child.workspace_id = survivor.workspace_id
        AND child.status = 'merged'
    )
  UNION
  SELECT family.survivor_id, family.workspace_id, child.id
  FROM families family
  JOIN $SCHEMA$.ga_visitors child
    ON child.merged_into_id = family.member_id
   AND child.workspace_id = family.workspace_id
   AND child.status = 'merged'
)
UPDATE $SCHEMA$.ga_visitors merged_visitor
SET person_external_id = NULL,
    updated_at = CURRENT_TIMESTAMP
FROM (
  SELECT DISTINCT member_id, workspace_id
  FROM families
  WHERE member_id <> survivor_id
) family_members
WHERE merged_visitor.id = family_members.member_id
  AND merged_visitor.workspace_id = family_members.workspace_id
  AND merged_visitor.person_external_id IS NOT NULL;
