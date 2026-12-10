defmodule Mix.Tasks.GoodAnalytics.SetupTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodAnalytics.PartitionManager
  alias GoodAnalytics.TestRepo
  alias Mix.Tasks.GoodAnalytics.Setup

  setup do
    previous_shell = Mix.shell()
    previous_repos = Application.get_env(:good_analytics, :ecto_repos)

    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(previous_shell)

      if is_nil(previous_repos) do
        Application.delete_env(:good_analytics, :ecto_repos)
      else
        Application.put_env(:good_analytics, :ecto_repos, previous_repos)
      end
    end)

    :ok
  end

  @tag :tmp_dir
  test "generates a setup migration that flushes before ensuring initial partitions", %{
    tmp_dir: tmp_dir
  } do
    Application.put_env(:good_analytics, :ecto_repos, [MyApp.Repo])

    File.cd!(tmp_dir, fn ->
      Setup.run([])
    end)

    [migration_path] =
      Path.join(tmp_dir, "priv/repo/migrations/*_setup_good_analytics.exs")
      |> Path.wildcard()

    assert Path.basename(migration_path) =~ ~r/^\d{14}_setup_good_analytics\.exs$/

    content = File.read!(migration_path)

    assert content == """
           defmodule MyApp.Repo.Migrations.SetupGoodAnalytics do
             use Ecto.Migration

             def up do
               GoodAnalytics.Migration.up()
               flush()
               GoodAnalytics.PartitionManager.ensure_initial_partitions()
             end

             def down, do: GoodAnalytics.Migration.down()
           end
           """

    assert {:defmodule, _, _} = Code.string_to_quoted!(content)
  end

  @tag :tmp_dir
  test "skips generation when a setup migration already exists", %{tmp_dir: tmp_dir} do
    Application.put_env(:good_analytics, :ecto_repos, [MyApp.Repo])

    migrations_dir = Path.join(tmp_dir, "priv/repo/migrations")
    File.mkdir_p!(migrations_dir)

    existing = Path.join(migrations_dir, "20260101000000_setup_good_analytics.exs")
    File.write!(existing, "# existing migration\n")

    File.cd!(tmp_dir, fn ->
      Setup.run([])
    end)

    assert Path.wildcard(Path.join(migrations_dir, "*_setup_good_analytics.exs")) == [existing]
    assert File.read!(existing) == "# existing migration\n"
  end

  @tag :tmp_dir
  test "raises when multiple setup migrations already exist", %{tmp_dir: tmp_dir} do
    Application.put_env(:good_analytics, :ecto_repos, [MyApp.Repo])

    migrations_dir = Path.join(tmp_dir, "priv/repo/migrations")
    File.mkdir_p!(migrations_dir)

    File.write!(Path.join(migrations_dir, "20260101000000_setup_good_analytics.exs"), "")
    File.write!(Path.join(migrations_dir, "20260102000000_setup_good_analytics.exs"), "")

    assert_raise Mix.Error, ~r/Multiple GoodAnalytics setup migrations found/, fn ->
      File.cd!(tmp_dir, fn ->
        Setup.run([])
      end)
    end
  end

  @tag :tmp_dir
  test "generated migration runs cleanly on a fresh schema and creates initial partitions", %{
    tmp_dir: tmp_dir
  } do
    Application.put_env(:good_analytics, :ecto_repos, [TestRepo])

    File.cd!(tmp_dir, fn ->
      Setup.run([])
    end)

    [migration_path] =
      Path.join(tmp_dir, "priv/test_repo/migrations/*_setup_good_analytics.exs")
      |> Path.wildcard()

    [{migration_mod, _bytecode}] = Code.compile_file(migration_path)
    test_version = 20_261_210_000_001

    Sandbox.mode(TestRepo, :auto)

    on_exit(fn ->
      :code.purge(migration_mod)
      :code.delete(migration_mod)
      TestRepo.query!("DELETE FROM public.schema_migrations WHERE version = $1", [test_version])

      case TestRepo.query("SELECT 1 FROM pg_namespace WHERE nspname = 'good_analytics'") do
        {:ok, %{num_rows: 1}} ->
          :ok

        _ ->
          TestRepo.query!("DELETE FROM public.schema_migrations WHERE version = 0")
          Ecto.Migrator.up(TestRepo, 0, GoodAnalytics.TestMigration, log: false)
      end

      Sandbox.mode(TestRepo, :manual)
    end)

    TestRepo.query!("DROP SCHEMA good_analytics CASCADE")

    assert :ok = Ecto.Migrator.up(TestRepo, test_version, migration_mod, log: false)

    {:ok, %{rows: rows}} =
      TestRepo.query("""
      SELECT inhrelid::regclass::text
      FROM pg_inherits
      WHERE inhparent = 'good_analytics.ga_events'::regclass
      """)

    partitions = Enum.map(rows, fn [name] -> name |> String.split(".") |> List.last() end)
    today = Date.utc_today()

    for offset <- 0..PartitionManager.months_ahead() do
      month_start = Date.new!(today.year, today.month, 1) |> Date.shift(month: offset)
      expected = PartitionManager.partition_name(month_start)
      assert expected in partitions
    end
  end
end
