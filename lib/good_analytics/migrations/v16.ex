defmodule GoodAnalytics.Migrations.V16 do
  @moduledoc """
  Exclude merged visitors from `idx_ga_visitors_person_external_id` and recover
  person identity from existing merge chains.

  Narrows `idx_ga_visitors_person_external_id` to active visitors
  (`WHERE person_external_id IS NOT NULL AND status <> 'merged'`) so merged
  rows can never block a survivor from holding a `person_external_id`.

  Also repairs pre-V16 merge chains ending at a non-merged survivor within the
  same workspace: copies missing `person_external_id`, `person_email`,
  `person_phone`, `person_name`, `person_metadata`, and earliest
  `identified_at` onto the survivor, promotes `'anonymous'` survivors to
  `'identified'` when person identity is recovered, and clears
  `person_external_id` on merged rows in valid families.

  Cycles, dangling targets, cross-workspace links, and GDPR-forgotten survivors
  (`Visitors.forget/1`, identified by epoch `first_seen_at` and `last_seen_at`)
  are left untouched. The migration acquires an `ACCESS EXCLUSIVE` lock on
  `ga_visitors` for its transaction and is idempotent. Rolling down clears
  colliding `person_external_id` values on merged rows before restoring the V15
  unique index while keeping recovered survivor identity fields.
  """

  use EctoEvolver.Version,
    otp_app: :good_analytics,
    version: "16",
    sql_path: "good_analytics/sql/versions"
end
