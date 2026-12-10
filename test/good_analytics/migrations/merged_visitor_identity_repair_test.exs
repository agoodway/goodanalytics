defmodule GoodAnalytics.Migrations.MergedVisitorIdentityRepairTest do
  use GoodAnalytics.DataCase, async: false

  alias EctoEvolver.Adapters.Postgres
  alias GoodAnalytics.Core.Visitors.Visitor

  test "narrows unique index, recovers person identity through merge chains, and is idempotent" do
    prefix = create_v15_visitors_schema()
    workspace_id = Uniq.UUID.uuid7()
    ext_id = "user-#{Uniq.UUID.uuid7()}"
    t1 = DateTime.add(DateTime.utc_now(), -300, :second)
    t2 = DateTime.add(t1, 60, :second)
    t3 = DateTime.add(t2, 60, :second)

    survivor =
      visitor(
        workspace_id,
        %{first_seen_at: t1, last_seen_at: t1, status: "anonymous"},
        prefix
      )

    intermediate =
      visitor(
        workspace_id,
        %{
          first_seen_at: t2,
          last_seen_at: t2,
          status: "merged",
          merged_into_id: survivor.id,
          person_email: "mid@example.test",
          person_phone: "+15550101",
          person_metadata: %{"mid" => true, "shared" => "mid"}
        },
        prefix
      )

    leaf =
      visitor(
        workspace_id,
        %{
          first_seen_at: t3,
          last_seen_at: t3,
          status: "merged",
          merged_into_id: intermediate.id,
          person_external_id: ext_id,
          person_email: "leaf@example.test",
          person_name: "Ada Lovelace",
          person_metadata: %{"leaf" => true, "shared" => "leaf"},
          identified_at: t2
        },
        prefix
      )

    # Under the V15 index, the merged leaf still blocks the survivor from taking ext_id.
    assert {:error, changeset} =
             survivor
             |> Visitor.identify_changeset(%{person_external_id: ext_id})
             |> TestRepo.update(prefix: prefix)

    assert {:workspace_id, {"has already been taken", _}} = hd(changeset.errors)

    [_, _, _, survivor_res, merged_res] = run_v16_up(prefix)
    assert survivor_res.num_rows == 1
    assert merged_res.num_rows == 1

    repaired = get_visitor!(prefix, survivor.id)
    assert repaired.status == "identified"
    assert repaired.person_external_id == ext_id
    assert repaired.person_email == "mid@example.test"
    assert repaired.person_phone == "+15550101"
    assert repaired.person_name == "Ada Lovelace"
    assert repaired.person_metadata == %{"mid" => true, "leaf" => true, "shared" => "mid"}
    assert repaired.identified_at == t2

    repaired_leaf = get_visitor!(prefix, leaf.id)
    assert repaired_leaf.status == "merged"
    assert repaired_leaf.merged_into_id == intermediate.id
    assert repaired_leaf.person_external_id == nil

    # Idempotent on re-run.
    [_, _, _, survivor_rerun, merged_rerun] = run_v16_up(prefix)
    assert survivor_rerun.num_rows == 0
    assert merged_rerun.num_rows == 0
    assert get_visitor!(prefix, survivor.id) == repaired

    # Index predicate excludes merged visitors.
    indexdef = index_def(prefix, "idx_ga_visitors_person_external_id")
    assert indexdef =~ "status"
    assert indexdef =~ "merged"

    # Re-identifying the survivor with the same external_id succeeds cleanly.
    assert {:ok, updated} =
             repaired
             |> Visitor.identify_changeset(%{
               person_external_id: ext_id,
               person_name: "Updated Name"
             })
             |> TestRepo.update(prefix: prefix)

    assert updated.person_external_id == ext_id
    assert updated.person_name == "Updated Name"

    # Rolling down restores the V15 index cleanly because merged rows no longer duplicate ext_id.
    run_v16_down(prefix)
    down_indexdef = index_def(prefix, "idx_ga_visitors_person_external_id")
    assert down_indexdef =~ "person_external_id IS NOT NULL"
    refute down_indexdef =~ "merged"
  end

  test "preserves existing survivor person fields and status while filling missing ones" do
    prefix = create_v15_visitors_schema()
    workspace_id = Uniq.UUID.uuid7()
    earlier = DateTime.add(DateTime.utc_now(), -300, :second)
    later = DateTime.add(earlier, 120, :second)

    survivor =
      visitor(
        workspace_id,
        %{
          first_seen_at: earlier,
          last_seen_at: later,
          status: "customer",
          person_external_id: "survivor-ext",
          person_email: "survivor@example.test",
          person_metadata: %{"tier" => "enterprise"},
          identified_at: later
        },
        prefix
      )

    merged =
      visitor(
        workspace_id,
        %{
          first_seen_at: later,
          last_seen_at: later,
          status: "merged",
          merged_into_id: survivor.id,
          person_external_id: "merged-ext",
          person_email: "merged@example.test",
          person_phone: "+15550199",
          person_name: "Grace Hopper",
          person_metadata: %{"tier" => "starter", "origin" => "partner"},
          identified_at: earlier
        },
        prefix
      )

    run_v16_up(prefix)

    repaired = get_visitor!(prefix, survivor.id)
    assert repaired.status == "customer"
    assert repaired.person_external_id == "survivor-ext"
    assert repaired.person_email == "survivor@example.test"
    assert repaired.person_phone == "+15550199"
    assert repaired.person_name == "Grace Hopper"
    assert repaired.person_metadata == %{"tier" => "enterprise", "origin" => "partner"}
    assert repaired.identified_at == earlier

    assert get_visitor!(prefix, merged.id).person_external_id == nil
  end

  test "leaves unrelated workspaces, broken links, and cycles untouched and lets active rows claim ids past dangling merged rows" do
    prefix = create_v15_visitors_schema()
    workspace_id = Uniq.UUID.uuid7()
    dangling_ext = "dangling-#{Uniq.UUID.uuid7()}"

    survivor = visitor(workspace_id, %{status: "anonymous"}, prefix)

    foreign =
      visitor(
        Uniq.UUID.uuid7(),
        %{
          status: "merged",
          merged_into_id: survivor.id,
          person_external_id: "foreign-ext",
          person_email: "foreign@example.test"
        },
        prefix
      )

    dangling =
      visitor(
        workspace_id,
        %{
          status: "merged",
          merged_into_id: Uniq.UUID.uuid7(),
          person_external_id: dangling_ext
        },
        prefix
      )

    cycle1 = visitor(workspace_id, %{status: "merged", person_external_id: "cycle-ext"}, prefix)
    cycle2 = visitor(workspace_id, %{status: "merged", merged_into_id: cycle1.id}, prefix)

    cycle1 =
      cycle1
      |> Ecto.Changeset.change(merged_into_id: cycle2.id)
      |> TestRepo.update!(prefix: prefix)

    before = [survivor, foreign, dangling, cycle1, cycle2]
    run_v16_up(prefix)
    assert Enum.map(before, &get_visitor!(prefix, &1.id)) == before

    # Because V16 excludes status = 'merged' from the unique index, the untouched
    # dangling merged row still cannot block an active visitor from taking dangling_ext.
    assert {:ok, claimed} =
             survivor
             |> Visitor.identify_changeset(%{
               person_external_id: dangling_ext,
               status: "identified"
             })
             |> TestRepo.update(prefix: prefix)

    assert claimed.person_external_id == dangling_ext

    # Rolling down clears colliding person_external_id on the merged row so the
    # V15 index rebuilds cleanly while active rows and non-colliding merged rows keep theirs.
    run_v16_down(prefix)
    down_indexdef = index_def(prefix, "idx_ga_visitors_person_external_id")
    assert down_indexdef =~ "person_external_id IS NOT NULL"
    refute down_indexdef =~ "merged"
    assert get_visitor!(prefix, survivor.id).person_external_id == dangling_ext
    assert get_visitor!(prefix, dangling.id).person_external_id == nil
    assert get_visitor!(prefix, cycle1.id).person_external_id == "cycle-ext"
  end

  test "does not restore PII onto GDPR-forgotten survivors" do
    prefix = create_v15_visitors_schema()
    workspace_id = Uniq.UUID.uuid7()
    epoch = ~U[1970-01-01 00:00:00Z]

    forgotten =
      visitor(
        workspace_id,
        %{
          status: "anonymous",
          first_seen_at: epoch,
          last_seen_at: epoch
        },
        prefix
      )

    merged_child =
      visitor(
        workspace_id,
        %{
          status: "merged",
          merged_into_id: forgotten.id,
          person_external_id: "erased-user",
          person_email: "erased@example.test",
          person_phone: "+15550111",
          person_name: "Erased Person",
          person_metadata: %{"secret" => true},
          identified_at: DateTime.utc_now()
        },
        prefix
      )

    [_, _, _, survivor_res, merged_res] = run_v16_up(prefix)
    assert survivor_res.num_rows == 0
    assert merged_res.num_rows == 0

    assert get_visitor!(prefix, forgotten.id) == forgotten
    assert get_visitor!(prefix, merged_child.id) == merged_child
  end

  test "skips conflicting active external_id on re-run and handles legacy null person_metadata" do
    prefix = create_v15_visitors_schema()
    workspace_id = Uniq.UUID.uuid7()
    ext_id = "shared-#{Uniq.UUID.uuid7()}"

    # Upgrade to V16 first so an active visitor and a merged row can share ext_id.
    run_v16_up(prefix)

    active_owner =
      visitor(workspace_id, %{status: "identified", person_external_id: ext_id}, prefix)

    survivor =
      visitor(workspace_id, %{status: "anonymous", person_metadata: nil}, prefix)

    merged =
      visitor(
        workspace_id,
        %{
          status: "merged",
          merged_into_id: survivor.id,
          person_external_id: ext_id,
          person_email: "recovered@example.test",
          person_metadata: %{"k" => "v"}
        },
        prefix
      )

    run_v16_up(prefix)

    assert get_visitor!(prefix, active_owner.id).person_external_id == ext_id
    repaired = get_visitor!(prefix, survivor.id)
    assert repaired.person_external_id == nil
    assert repaired.person_email == "recovered@example.test"
    assert repaired.person_metadata == %{"k" => "v"}
    assert repaired.status == "identified"
    assert get_visitor!(prefix, merged.id).person_external_id == nil
  end

  defp create_v15_visitors_schema do
    prefix = "v16_repair_#{System.unique_integer([:positive])}"
    escaped = Postgres.escape_identifier(prefix)
    base = Postgres.escape_identifier(GoodAnalytics.schema_name())

    TestRepo.query!("CREATE SCHEMA #{escaped}")

    TestRepo.query!(
      "CREATE TABLE #{escaped}.ga_visitors (LIKE #{base}.ga_visitors INCLUDING DEFAULTS INCLUDING CONSTRAINTS)"
    )

    # Create idx_ga_visitors_person_external_id with the pre-V16 definition.
    TestRepo.query!("""
    CREATE UNIQUE INDEX idx_ga_visitors_person_external_id
      ON #{escaped}.ga_visitors (workspace_id, person_external_id)
      WHERE person_external_id IS NOT NULL
    """)

    prefix
  end

  defp run_v16_up(prefix) do
    run_sql_file("good_analytics/sql/versions/v16/v16_up.sql", prefix)
  end

  defp run_v16_down(prefix) do
    run_sql_file("good_analytics/sql/versions/v16/v16_down.sql", prefix)
  end

  defp run_sql_file(rel_path, prefix) do
    :good_analytics
    |> :code.priv_dir()
    |> Path.join(rel_path)
    |> File.read!()
    |> String.replace("$SCHEMA$", Postgres.escape_identifier(prefix))
    |> String.split("--SPLIT--")
    |> Enum.map(&TestRepo.query!/1)
  end

  defp index_def(prefix, name) do
    %{rows: [[indexdef]]} =
      TestRepo.query!(
        "SELECT indexdef FROM pg_indexes WHERE schemaname = $1 AND tablename = 'ga_visitors' AND indexname = $2",
        [prefix, name]
      )

    indexdef
  end

  defp get_visitor!(prefix, id) do
    TestRepo.get!(from(v in Visitor, prefix: ^prefix), id)
  end

  defp visitor(workspace_id, attrs, prefix) do
    now = DateTime.utc_now()

    %Visitor{id: Uniq.UUID.uuid7()}
    |> Visitor.changeset(
      Map.merge(%{workspace_id: workspace_id, first_seen_at: now, last_seen_at: now}, attrs)
    )
    |> TestRepo.insert!(prefix: prefix)
  end
end
